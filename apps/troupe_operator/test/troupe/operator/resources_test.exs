defmodule Troupe.Operator.ResourcesTest do
  @moduledoc """
  What one `WorkerProfile` becomes.

  This is the function the operator's correctness mostly rests on, and it is pure, so
  the interesting cases can be checked here rather than by waiting on a cluster. The
  cluster test that follows proves the objects are accepted; these prove they say what
  they should.
  """

  use ExUnit.Case, async: true

  import Troupe.Operator.Fixtures

  alias Troupe.MCP.Server
  alias Troupe.Operator.{Names, Resources, Settings}
  alias Troupe.Policy
  alias Troupe.WorkerProfile, as: Profile

  setup do
    profile = Profile.from_resource(profile())
    policy = Policy.from_resource(policy())
    # A region that is not the default, so an assertion about it is an assertion that the
    # value travelled rather than that two constants happen to match.
    settings = %Settings{tls_secret_name: "workers-tls", object_store_region: "eu-west-1"}

    %{
      resources: Resources.for_profile(profile, policy, settings),
      profile: profile,
      policy: policy,
      settings: settings
    }
  end

  test "every object listed in the architecture exists", %{resources: resources} do
    assert find(resources, "Namespace", "troupe-w-dev")
    assert find(resources, "ServiceAccount", "troupe-worker")
    assert find(resources, "StatefulSet", "troupe-w-dev")
    assert find(resources, "Service", "troupe-w-dev")
    assert find(resources, "NetworkPolicy", "troupe-w-dev")
    assert find(resources, "PodDisruptionBudget", "troupe-w-dev")

    # One Service and one Ingress per pod, addressed by ordinal.
    assert find(resources, "Service", "dev-0")
    assert find(resources, "Service", "dev-1")
    assert find(resources, "Ingress", "dev-0")
    assert find(resources, "Ingress", "dev-1")

    # One claim per granted team volume, plus the org volume.
    assert find(resources, "PersistentVolumeClaim", "team-dev")
    assert find(resources, "PersistentVolumeClaim", "team-ux")
    assert find(resources, "PersistentVolumeClaim", "org")
  end

  test "everything namespaced lands in the profile's namespace and carries its labels",
       %{resources: resources} do
    for resource <- resources, resource["kind"] != "Namespace" do
      assert get_in(resource, ["metadata", "namespace"]) == "troupe-w-dev",
             "#{resource["kind"]}/#{get_in(resource, ["metadata", "name"])} is in the wrong namespace"

      assert get_in(resource, ["metadata", "labels", "troupe.dev/profile"]) == "dev"
    end
  end

  test "what the operator wrote is marked, and what Kubernetes writes for it is not",
       %{resources: resources} do
    # A StatefulSet copies its selector onto the PVCs it creates from its volume claim
    # templates, so a live session's working copy would otherwise look exactly like
    # something to prune. It did, once.
    for resource <- resources do
      assert get_in(resource, ["metadata", "labels", Names.managed_label()]) == "operator"
    end

    template =
      hd(get_in(find(resources, "StatefulSet", "troupe-w-dev"), ["spec", "volumeClaimTemplates"]))

    refute get_in(template, ["metadata", "labels"])

    # And the selector stays what it was, because a StatefulSet's is immutable.
    selector =
      get_in(find(resources, "StatefulSet", "troupe-w-dev"), ["spec", "selector", "matchLabels"])

    refute Map.has_key?(selector, Names.managed_label())
    assert selector == Names.labels("dev")
  end

  test "nothing carries an owner reference, because one would not survive", %{
    resources: resources
  } do
    # Owner references may not cross namespaces, and these objects live in
    # `troupe-w-dev` while the profile lives in `troupe-system`. Kubernetes treats such
    # an owner as missing and garbage-collects the dependent — which it did, once,
    # taking a whole StatefulSet with it seconds after the operator created it.
    for resource <- resources do
      refute get_in(resource, ["metadata", "ownerReferences"]),
             "#{resource["kind"]}/#{get_in(resource, ["metadata", "name"])} has an owner reference"
    end
  end

  test "every object is identifiable for pruning", %{resources: resources} do
    identities = Resources.identities(resources)

    assert MapSet.member?(identities, {"apps/v1", "StatefulSet", "troupe-w-dev"})
    assert MapSet.member?(identities, {"networking.k8s.io/v1", "Ingress", "dev-1"})
    assert MapSet.size(identities) == length(resources)
  end

  test "scaling down removes an ingress from the desired set, so pruning will delete it",
       %{policy: policy, settings: settings} do
    two = profile() |> Profile.from_resource() |> Resources.for_profile(policy, settings)

    one =
      [replicas: 1]
      |> profile()
      |> Profile.from_resource()
      |> Resources.for_profile(policy, settings)

    gone = MapSet.difference(Resources.identities(two), Resources.identities(one))

    assert MapSet.member?(gone, {"networking.k8s.io/v1", "Ingress", "dev-1"})
    assert MapSet.member?(gone, {"v1", "Service", "dev-1"})
  end

  # The level the pods need, for all three modes, so a cluster whose default is higher
  # admits them. Measured against a real API server, at each level, with the pod these
  # settings make: in a user namespace `baseline` and `restricted` both refuse the worker's
  # unmasked `/proc`, and `restricted` admits everything else.
  describe "the namespace's Pod Security labels" do
    test "say privileged where pods run in user namespaces of their own", context do
      settings = %{context.settings | pod_security_labels: true, worker_user_namespaces: true}

      assert pod_security(Resources.for_profile(context.profile, context.policy, settings)) == %{
               "pod-security.kubernetes.io/enforce" => "privileged",
               "pod-security.kubernetes.io/audit" => "privileged",
               "pod-security.kubernetes.io/warn" => "privileged"
             }
    end

    test "say privileged for an Unconfined seccomp profile, restricted otherwise", context do
      for {type, path, level} <- [
            {"Unconfined", nil, "privileged"},
            {"Localhost", "troupe/worker.json", "restricted"},
            {"RuntimeDefault", nil, "restricted"}
          ] do
        settings = %{
          context.settings
          | pod_security_labels: true,
            worker_seccomp_type: type,
            worker_seccomp_profile: path,
            worker_apparmor_profile: "troupe-worker"
        }

        labels = pod_security(Resources.for_profile(context.profile, context.policy, settings))
        assert labels["pod-security.kubernetes.io/enforce"] == level, type
        assert Map.values(labels) == [level, level, level]
      end
    end

    test "are not written where the installation turns them off", context do
      settings = %{context.settings | worker_user_namespaces: true}
      assert pod_security(Resources.for_profile(context.profile, context.policy, settings)) == %{}

      # And the namespace keeps what makes it a worker namespace either way.
      labels =
        get_in(find(context.resources, "Namespace", "troupe-w-dev"), ["metadata", "labels"])

      assert labels["troupe.dev/workers"] == "true"
    end
  end

  describe "addressing" do
    test "each pod is reachable at <ordinal>-<profile>.workers.<domain>", %{resources: resources} do
      hosts =
        resources
        |> all("Ingress")
        |> Enum.map(&get_in(&1, ["spec", "rules", Access.at(0), "host"]))

      assert hosts == ["0-dev.workers.example.test", "1-dev.workers.example.test"]
    end

    test "a pod's host is one label under the workers domain, so one wildcard covers all",
         %{resources: resources} do
      # The property, not the spelling: a DNS wildcard matches exactly one label, so
      # `*.workers.example.test` covers a pod only while the ordinal and the profile
      # share a label. A dot between them would need a record and a certificate per
      # profile, and creating a profile in the panel would stop being self-service.
      for ingress <- all(resources, "Ingress") do
        host = get_in(ingress, ["spec", "rules", Access.at(0), "host"])
        assert String.ends_with?(host, ".workers.example.test")

        label = String.replace_suffix(host, ".workers.example.test", "")
        refute String.contains?(label, "."), "#{host} is more than one label deep"
      end
    end

    test "a per-pod Service selects exactly one pod", %{resources: resources} do
      selector = get_in(find(resources, "Service", "dev-1"), ["spec", "selector"])
      assert selector["statefulset.kubernetes.io/pod-name"] == "troupe-w-dev-1"
    end

    test "the headless Service is the StatefulSet's, and has no cluster IP", %{
      resources: resources
    } do
      assert get_in(find(resources, "Service", "troupe-w-dev"), ["spec", "clusterIP"]) == "None"

      assert get_in(find(resources, "StatefulSet", "troupe-w-dev"), ["spec", "serviceName"]) ==
               "troupe-w-dev"
    end

    test "the ingress carries a long read timeout, because the harness connection is one",
         %{resources: resources} do
      annotations = get_in(find(resources, "Ingress", "dev-0"), ["metadata", "annotations"])
      assert annotations["nginx.ingress.kubernetes.io/proxy-read-timeout"] == "3600"
    end

    test "TLS is attached per host when the installation has a certificate", %{
      resources: resources
    } do
      assert [%{"hosts" => ["0-dev.workers.example.test"], "secretName" => "workers-tls"}] =
               get_in(find(resources, "Ingress", "dev-0"), ["spec", "tls"])
    end

    test "a cert-manager issuer gives each pod its own certificate and its own secret",
         %{profile: profile, policy: policy} do
      settings = %Settings{
        ingress_class_name: "nginx",
        cert_issuer: "letsencrypt",
        tls_secret_name: "workers-tls"
      }

      resources = Resources.for_profile(profile, policy, settings)

      for ordinal <- [0, 1] do
        ingress = find(resources, "Ingress", "dev-#{ordinal}")
        host = "#{ordinal}-dev.workers.example.test"

        # Its own secret, so two pods do not overwrite each other's certificate, and the
        # issuer annotation, which is what makes cert-manager fill it.
        assert [%{"hosts" => [^host], "secretName" => secret}] = get_in(ingress, ["spec", "tls"])
        assert secret == "dev-#{ordinal}-tls"

        annotations = get_in(ingress, ["metadata", "annotations"])
        assert annotations["cert-manager.io/cluster-issuer"] == "letsencrypt"
        # And the controller's own annotations are still there.
        assert annotations["nginx.ingress.kubernetes.io/proxy-read-timeout"] == "3600"
      end
    end

    test "the issuer wins over a shared secret, because both would be a certificate nobody owns",
         %{profile: profile, policy: policy} do
      settings = %Settings{cert_issuer: "letsencrypt", tls_secret_name: "workers-tls"}
      resources = Resources.for_profile(profile, policy, settings)

      assert [%{"secretName" => "dev-0-tls"}] =
               get_in(find(resources, "Ingress", "dev-0"), ["spec", "tls"])
    end
  end

  describe "identity" do
    test "the ServiceAccount token is not automounted", %{resources: resources} do
      assert find(resources, "ServiceAccount", "troupe-worker")["automountServiceAccountToken"] ==
               false

      pod = pod_spec(resources)
      assert pod["automountServiceAccountToken"] == false
      assert pod["serviceAccountName"] == "troupe-worker"
    end

    test "the pod gets audience-scoped tokens and nothing else", %{resources: resources} do
      token = Enum.find(pod_spec(resources)["volumes"], &(&1["name"] == "enrolment-token"))
      sources = Enum.map(get_in(token, ["projected", "sources"]), & &1["serviceAccountToken"])

      by_audience = Map.new(sources, &{&1["audience"], &1})

      # Two, and each good in exactly one place: the token the plane accepts cannot open
      # a session key, and the one the key manager accepts cannot enrol.
      assert Map.keys(by_audience) |> Enum.sort() ==
               Enum.sort([Names.enrolment_audience(), Names.kms_audience()])

      assert by_audience["troupe-plane"]["path"] == "token"
      assert by_audience["troupe-kms"]["path"] == "kms-token"

      # A token scoped to one audience cannot be replayed against the Kubernetes API,
      # which is the point of not automounting the real one.
      for source <- sources, do: assert(source["expirationSeconds"] <= 3600)
    end

    # Decision 753: where the installation makes an OpenBao role per profile, the pod logs
    # in as its profile's, which is the role that profile's policy is bound to.
    test "the pod logs in to OpenBao as its profile's own role where there is one per profile",
         %{profile: profile, policy: policy} do
      env =
        profile
        |> Resources.for_profile(policy, %Settings{bao_role_per_profile: true})
        |> container()
        |> Map.fetch!("env")

      assert %{"name" => "TROUPE_BAO_ROLE", "value" => "troupe-worker-dev"} in env
    end

    # And where it makes none, the pod is told nothing and logs in as `troupe-worker`, so
    # an existing installation's pod template is the one it had.
    test "the pod is told no OpenBao role where every pod shares one", %{resources: resources} do
      refute Enum.find(container(resources)["env"], &(&1["name"] == "TROUPE_BAO_ROLE"))
    end

    # The mount it logs in at is the installation's, as the plane's is: named where it is
    # not `kubernetes`, and otherwise the pod template is the one it had.
    test "the pod logs in at the installation's Kubernetes-auth mount", %{
      profile: profile,
      policy: policy
    } do
      env =
        profile
        |> Resources.for_profile(policy, %Settings{bao_auth_path: "kubernetes-eu"})
        |> container()
        |> Map.fetch!("env")

      assert %{"name" => "TROUPE_BAO_AUTH_PATH", "value" => "kubernetes-eu"} in env
    end

    test "the pod is told no mount where it is the default", %{resources: resources} do
      refute Enum.find(container(resources)["env"], &(&1["name"] == "TROUPE_BAO_AUTH_PATH"))
    end
  end

  describe "volumes" do
    test "a team granted rw is mounted writable; one granted ro is not", %{resources: resources} do
      mounts = container(resources)["volumeMounts"]

      assert %{"mountPath" => "/mnt/teams/dev", "readOnly" => false} =
               Enum.find(mounts, &(&1["name"] == "team-dev"))

      assert %{"mountPath" => "/mnt/teams/ux", "readOnly" => true} =
               Enum.find(mounts, &(&1["name"] == "team-ux"))
    end

    test "the read-only grant is enforced by the claim, not only by the mount",
         %{resources: resources} do
      assert get_in(find(resources, "PersistentVolumeClaim", "team-ux"), ["spec", "accessModes"]) ==
               ["ReadOnlyMany"]

      assert get_in(find(resources, "PersistentVolumeClaim", "team-dev"), ["spec", "accessModes"]) ==
               ["ReadWriteMany"]
    end

    test "the claim that is created is the claim that is mounted", %{policy: policy, settings: settings} do
      # The plane names a team's claim `troupe-team-<name>`; the operator's own default is
      # `team-<name>`. The mount preferred the plane's name and creation always used the
      # operator's, so the operator built a claim nothing referenced and asked the
      # scheduler for one that did not exist. A pod in that state is not degraded — it is
      # `Pending` forever, which is every session on the profile.
      #
      # Asserted as one equality rather than two literals, because two literals is what
      # the bug was.
      profile =
        Profile.from_resource(
          profile(
            teams: [
              %{
                "name" => "platform-admins",
                "claimName" => "troupe-team-platform-admins",
                "mode" => "ro",
                "storageClassName" => "standard",
                "size" => "10Gi"
              }
            ]
          )
        )

      resources = Resources.for_profile(profile, policy, settings)

      mounted =
        container(resources)["volumeMounts"]
        |> Enum.find(&(&1["mountPath"] == "/mnt/teams/platform-admins"))

      volume =
        get_in(find(resources, "StatefulSet", "troupe-w-dev"), [
          "spec",
          "template",
          "spec",
          "volumes"
        ])
        |> Enum.find(&(&1["name"] == mounted["name"]))

      claimed = get_in(volume, ["persistentVolumeClaim", "claimName"])

      assert claimed == "troupe-team-platform-admins"
      assert find(resources, "PersistentVolumeClaim", claimed)
    end

    test "a team that declares no claim name still gets the operator's own",
         %{resources: resources} do
      # The fixture's teams declare none, which is why this bug hid: both sides computed
      # `team-<name>` and agreed by coincidence rather than by construction.
      assert find(resources, "PersistentVolumeClaim", Names.team_claim("dev"))
    end

    test "the org volume is read-only however it was asked for", %{resources: resources} do
      assert %{"readOnly" => true} =
               Enum.find(container(resources)["volumeMounts"], &(&1["name"] == "org"))

      assert get_in(find(resources, "PersistentVolumeClaim", "org"), ["spec", "accessModes"]) ==
               ["ReadOnlyMany"]
    end

    test "a profile without orgMount gets no org volume at all", %{
      policy: policy,
      settings: settings
    } do
      resources =
        [orgMount: false]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, settings)

      refute find(resources, "PersistentVolumeClaim", "org")
      refute Enum.find(container(resources)["volumeMounts"], &(&1["name"] == "org"))
    end

    test "each pod gets its own data volume from the StatefulSet's template",
         %{resources: resources} do
      assert [%{"metadata" => %{"name" => "data"}, "spec" => spec}] =
               get_in(find(resources, "StatefulSet", "troupe-w-dev"), [
                 "spec",
                 "volumeClaimTemplates"
               ])

      assert spec["accessModes"] == ["ReadWriteOnce"]

      assert %{"mountPath" => "/var/lib/troupe"} =
               Enum.find(container(resources)["volumeMounts"], &(&1["name"] == "data"))
    end

    test "and the worker is told to write there", %{resources: resources} do
      # The mount was asserted above and the volume was empty on every cluster this has
      # ever run on: nothing set `TROUPE_STATE_HOME`, so the worker wrote to
      # `$HOME/.local/state/troupe` — the container's own ephemeral layer — and the claim
      # this profile provisions held nothing. Sealed segments, materialised bundles and
      # restored workspaces were all re-fetched on every restart, and the volume's size
      # class decided nothing.
      #
      # Asserted as the *same path* rather than as a literal, because a mount and an
      # environment variable that merely both exist is exactly the state this was in.
      env = Map.new(container(resources)["env"], &{&1["name"], &1["value"]})
      mount = Enum.find(container(resources)["volumeMounts"], &(&1["name"] == "data"))

      assert env["TROUPE_STATE_HOME"] == mount["mountPath"]
    end
  end

  describe "the workload" do
    test "pods are replaced on delete, never rolled", %{resources: resources} do
      # A pod holds live sessions: a rolling update on an image change would kill work
      # in progress.
      assert get_in(find(resources, "StatefulSet", "troupe-w-dev"), ["spec", "updateStrategy"]) ==
               %{"type" => "OnDelete"}
    end

    test "the pod is told where the plane, the KMS and object storage are",
         %{resources: resources} do
      env = Map.new(container(resources)["env"], &{&1["name"], &1["value"]})

      assert env["TROUPE_PROFILE"] == "dev"
      assert env["TROUPE_NAMESPACE"] == "troupe-w-dev"
      assert env["TROUPE_PLANE_CONTROL"] =~ "troupe-plane-control"
      assert env["TROUPE_BAO_ADDR"] =~ "openbao"
      assert env["TROUPE_OBJECT_BUCKET"] == "troupe-sessions"
      # SigV4 signs the region string, so a pod left on the default signs `us-east-1` at
      # a bucket that is not there. The plane was always told; the pods, which write most
      # of a session's log, were not.
      assert env["TROUPE_OBJECT_REGION"] == "eu-west-1"
      assert env["TROUPE_SESSIONS_PER_POD"] == "4"
    end

    test "the LLM credential arrives from a secret, never as a value", %{resources: resources} do
      key = Enum.find(container(resources)["env"], &(&1["name"] == "TROUPE_API_KEY"))

      assert get_in(key, ["valueFrom", "secretKeyRef"]) == %{
               "name" => "llm-credentials",
               "key" => "api-key"
             }

      refute Map.has_key?(key, "value")
    end

    # Decision 862: whether a person may offer the pods their own tools is the plane's to
    # send with each activation, as `repositoryOverridesBundle` is (Decision 826), so a
    # profile that forbids it renders exactly what one that does not renders: no new pod
    # template, no pod replaced to change it.
    test "personalTools changes nothing the operator renders", context do
      forbidding =
        profile()
        |> put_in(["spec", "personalTools"], "forbid")
        |> Profile.from_resource()

      assert Resources.for_profile(forbidding, context.policy, context.settings) ==
               context.resources
    end

    # #965: whether the profile's sessions may propose to a team's or the organisation's
    # memory is the plane's to read at each proposal, so a profile that switches them off
    # renders what one that does not renders, and no pod is replaced to change it.
    test "memoryProposals changes nothing the operator renders", context do
      quiet =
        profile()
        |> put_in(["spec", "memoryProposals"], false)
        |> Profile.from_resource()

      assert Resources.for_profile(quiet, context.policy, context.settings) == context.resources
    end

    # #1239: what makes a session sensitive and what it is refused then are the plane's to
    # send at every activation, so a profile that says them renders what one that does not
    # renders, and no pod is replaced to change them.
    test "sensitive changes nothing the operator renders", context do
      marked =
        profile()
        |> put_in(["spec", "sensitive"], %{
          "markedBy" => ["mcp(records.*)"],
          "deny" => ["publish_artifact"],
          "sharing" => "deny"
        })
        |> Profile.from_resource()

      assert Resources.for_profile(marked, context.policy, context.settings) == context.resources
    end

    test "the container drops every capability", %{resources: resources} do
      security = container(resources)["securityContext"]
      assert security["allowPrivilegeEscalation"] == false
      assert security["capabilities"]["drop"] == ["ALL"]
    end

    # Every command on a pod runs in bubblewrap, which needs a user namespace, and the
    # runtime's default seccomp profile refuses one: the worker container's profile is
    # the installation's choice, and the pod around it keeps the runtime's default.
    test "the worker container gets the installation's Localhost seccomp profile", context do
      settings = %{
        context.settings
        | worker_seccomp_type: "Localhost",
          worker_seccomp_profile: "troupe/worker.json"
      }

      resources = Resources.for_profile(context.profile, context.policy, settings)

      assert container(resources)["securityContext"]["seccompProfile"] == %{
               "type" => "Localhost",
               "localhostProfile" => "troupe/worker.json"
             }

      assert pod_spec(resources)["securityContext"]["seccompProfile"] == %{
               "type" => "RuntimeDefault"
             }
    end

    test "Unconfined, where the installation chose it, reaches the worker container", context do
      settings = %{context.settings | worker_seccomp_type: "Unconfined"}
      resources = Resources.for_profile(context.profile, context.policy, settings)

      assert container(resources)["securityContext"]["seccompProfile"] == %{
               "type" => "Unconfined"
             }

      assert pod_spec(resources)["securityContext"]["seccompProfile"] == %{
               "type" => "RuntimeDefault"
             }
    end

    test "with nothing chosen the worker container keeps the runtime's default",
         %{resources: resources} do
      assert container(resources)["securityContext"]["seccompProfile"] == %{
               "type" => "RuntimeDefault"
             }
    end

    # Bubblewrap mounts a fresh /proc for the sandbox, which the kernel refuses inside a user
    # namespace while the container's own /proc has paths masked over, and Kubernetes
    # unmasks it only for a pod in a user namespace of its own.
    test "with user namespaces on, the pod has its own and the worker's /proc is unmasked",
         context do
      settings = %{context.settings | worker_user_namespaces: true}
      resources = Resources.for_profile(context.profile, context.policy, settings)

      assert pod_spec(resources)["hostUsers"] == false
      assert container(resources)["securityContext"]["procMount"] == "Unmasked"
      # Everything else about the container's confinement is as it was.
      assert container(resources)["securityContext"]["capabilities"]["drop"] == ["ALL"]
      assert container(resources)["securityContext"]["allowPrivilegeEscalation"] == false
      assert pod_spec(resources)["securityContext"]["runAsNonRoot"] == true
    end

    test "with user namespaces off, neither is rendered: no unmasked /proc on the node's users",
         %{resources: resources} do
      refute Map.has_key?(pod_spec(resources), "hostUsers")
      refute Map.has_key?(container(resources)["securityContext"], "procMount")
    end

    test "an unmasked /proc is never rendered without the pod's own user namespace", context do
      for on <- [true, false], type <- ["Localhost", "RuntimeDefault", "Unconfined"] do
        settings = %{
          context.settings
          | worker_user_namespaces: on,
            worker_seccomp_type: type,
            worker_seccomp_profile: "troupe/worker.json"
        }

        resources = Resources.for_profile(context.profile, context.policy, settings)
        unmasked? = container(resources)["securityContext"]["procMount"] == "Unmasked"

        assert unmasked? == on
        assert unmasked? == (pod_spec(resources)["hostUsers"] == false)
      end
    end

    # Where a node enforces AppArmor, the runtime's default profile refuses bubblewrap's
    # mounts, and a kernel that restricts unprivileged user namespaces refuses an unconfined
    # process the sandbox's uid map: the worker container runs under the installation's
    # profile, and nothing else about its confinement changes.
    test "the worker container runs under the installation's Localhost AppArmor profile",
         context do
      settings = %{
        context.settings
        | worker_apparmor_profile: "troupe-worker",
          worker_user_namespaces: true,
          worker_seccomp_type: "Localhost",
          worker_seccomp_profile: "troupe/worker.json"
      }

      resources = Resources.for_profile(context.profile, context.policy, settings)
      security = container(resources)["securityContext"]

      assert security["appArmorProfile"] == %{
               "type" => "Localhost",
               "localhostProfile" => "troupe-worker"
             }

      assert security["procMount"] == "Unmasked"
      assert pod_spec(resources)["hostUsers"] == false
      assert security["seccompProfile"]["localhostProfile"] == "troupe/worker.json"
      assert security["capabilities"]["drop"] == ["ALL"]
      assert security["allowPrivilegeEscalation"] == false
      # The pod as a whole, and so anything else that ever runs in it, keeps the runtime's.
      refute Map.has_key?(pod_spec(resources)["securityContext"], "appArmorProfile")
    end

    test "with no AppArmor profile named, the container keeps the runtime's default",
         %{resources: resources} do
      refute Map.has_key?(container(resources)["securityContext"], "appArmorProfile")
    end

    test "a seccomp profile no kubelet takes is refused, not rendered", context do
      for {type, path} <- [{"Localhost", nil}, {"Localhost", ""}, {"unconfined", nil}, {nil, nil}] do
        settings = %{context.settings | worker_seccomp_type: type, worker_seccomp_profile: path}

        assert_raise ArgumentError, ~r/seccomp profile/, fn ->
          Resources.for_profile(context.profile, context.policy, settings)
        end
      end
    end

    test "a disruption budget keeps more than one pod from going at once",
         %{resources: resources} do
      assert get_in(find(resources, "PodDisruptionBudget", "troupe-w-dev"), [
               "spec",
               "maxUnavailable"
             ]) == 1
    end
  end

  describe "network" do
    test "the policy denies by default in both directions", %{resources: resources} do
      spec = get_in(find(resources, "NetworkPolicy", "troupe-w-dev"), ["spec"])
      assert Enum.sort(spec["policyTypes"]) == ["Egress", "Ingress"]
    end

    test "ingress comes only from the ingress controller, on the harness port",
         %{resources: resources} do
      assert [rule] =
               get_in(find(resources, "NetworkPolicy", "troupe-w-dev"), ["spec", "ingress"])

      assert [%{"namespaceSelector" => %{"matchLabels" => labels}}] = rule["from"]
      assert labels == %{"troupe.dev/ingress" => "true"}
      assert rule["ports"] == [%{"protocol" => "TCP", "port" => 4000}]
    end

    test "egress reaches DNS and the plane's control port", %{resources: resources} do
      rules = get_in(find(resources, "NetworkPolicy", "troupe-w-dev"), ["spec", "egress"])
      ports = rules |> Enum.flat_map(&(&1["ports"] || [])) |> Enum.map(& &1["port"])

      assert 53 in ports
      assert 4001 in ports
    end

    test "without Cilium there is no FQDN policy, and with it there is",
         %{profile: profile, policy: policy} do
      without = Resources.for_profile(profile, policy, %Settings{cilium_available: false})
      assert all(without, "CiliumNetworkPolicy") == []

      with_cilium = Resources.for_profile(profile, policy, %Settings{cilium_available: true})
      assert [cilium] = all(with_cilium, "CiliumNetworkPolicy")

      names =
        cilium
        |> get_in(["spec", "egress"])
        |> Enum.flat_map(&(&1["toFQDNs"] || []))
        |> Enum.map(& &1["matchName"])

      # Exactly what the profile declared — each destination once, and nothing it did not
      # declare.
      assert Enum.sort(names) ==
               Enum.sort([
                 "llm.internal.test",
                 "mcp.internal.test",
                 "api.anthropic.com",
                 "github.com"
               ])

      assert Enum.sort(names) == Enum.sort(Profile.egress_destinations(profile))
    end

    test "with Cilium, nothing reaches outside the cluster but the FQDN rules",
         %{profile: profile, policy: policy} do
      resources = Resources.for_profile(profile, policy, %Settings{cilium_available: true})
      rules = get_in(find(resources, "NetworkPolicy", "troupe-w-dev"), ["spec", "egress"])

      # Cilium admits the union of every policy that selects a pod, so one address block
      # in the NetworkPolicy would be wider than the allowlist whatever the FQDN rules say.
      refute Enum.any?(rules, fn rule -> Enum.any?(rule["to"], &Map.has_key?(&1, "ipBlock")) end)
      refute Jason.encode!(resources) =~ "0.0.0.0/0"

      # And nothing in either policy is open-ended: a NetworkPolicy rule with no `to` admits
      # every destination on its ports, and a Cilium rule with no peer is the same.
      assert Enum.all?(rules, &match?([_ | _], &1["to"]))

      [cilium] = all(resources, "CiliumNetworkPolicy")

      for rule <- get_in(cilium, ["spec", "egress"]) do
        assert Enum.any?(["toEndpoints", "toFQDNs", "toCIDR"], &match?([_ | _], rule[&1])),
               "an egress rule with no peer: #{inspect(rule)}"
      end
    end

    test "without Cilium, public addresses are open on 443 and 80 and nothing else is",
         %{profile: profile, policy: policy} do
      # Plain NetworkPolicy has no way to name a host, so this is the documented gap
      # (docs/admin/configuration.md, Part E) rather than the allowlist. Pinned, so that
      # widening it is a decision somebody makes on purpose.
      resources = Resources.for_profile(profile, policy, %Settings{cilium_available: false})
      rules = get_in(find(resources, "NetworkPolicy", "troupe-w-dev"), ["spec", "egress"])

      assert [public] =
               Enum.filter(rules, fn rule ->
                 Enum.any?(rule["to"], &Map.has_key?(&1, "ipBlock"))
               end)

      assert [%{"ipBlock" => %{"cidr" => "0.0.0.0/0", "except" => except}}] = public["to"]

      # The shared address space as well (issue #361), where a cloud's metadata service
      # answers on 80.
      assert Enum.sort(except) == [
               "10.0.0.0/8",
               "100.64.0.0/10",
               "169.254.0.0/16",
               "172.16.0.0/12",
               "192.168.0.0/16"
             ]

      assert public["ports"] == [
               %{"protocol" => "TCP", "port" => 443},
               %{"protocol" => "TCP", "port" => 80}
             ]
    end

    test "without Cilium, an object store and OpenBao outside the cluster are admitted on their own ports",
         %{profile: profile, policy: policy} do
      # The public rule is 443 and 80, so a hosted object store on 9000 was admitted by no
      # rule and no session activated. A NetworkPolicy cannot name the host, so each gets
      # the public rule's addresses on its own port, and the public rule stays as it was.
      settings = %Settings{
        cilium_available: false,
        object_store_endpoint: "https://objects.example.test:9000",
        bao_address: "https://bao.example.test:8200"
      }

      rules = egress(Resources.for_profile(profile, policy, settings))

      assert Enum.sort(address_rules(rules)) ==
               Enum.sort([
                 public_addresses_on([443, 80]),
                 public_addresses_on([9000]),
                 public_addresses_on([8200])
               ])

      refute namespace_rule("troupe-system", 9000) in rules
      refute namespace_rule("troupe-system", 8200) in rules
    end

    test "without Cilium, a name on 443 or 80 needs nothing the public rule does not give",
         %{profile: profile, policy: policy} do
      settings = %Settings{
        cilium_available: false,
        object_store_endpoint: "https://objects.example.test",
        bao_address: "http://bao.example.test"
      }

      rules = egress(Resources.for_profile(profile, policy, settings))

      assert address_rules(rules) == [public_addresses_on([443, 80])]
    end

    test "without Cilium, an object store and OpenBao at a private address are that address on its port",
         %{profile: profile, policy: policy} do
      # The public rule leaves the private ranges out, so an object store on the office
      # network was admitted on no port at all. An address needs no name to be written in
      # a NetworkPolicy, so it is admitted as itself, and nothing else in its range is.
      settings = %Settings{
        cilium_available: false,
        object_store_endpoint: "http://10.20.0.5:9000",
        bao_address: "https://[fd00::7]:8200"
      }

      rules = egress(Resources.for_profile(profile, policy, settings))

      assert Enum.sort(address_rules(rules)) ==
               Enum.sort([
                 public_addresses_on([443, 80]),
                 one_address_on("10.20.0.5/32", 9000),
                 one_address_on("fd00::7/128", 8200)
               ])
    end

    test "without Cilium, a public address is that address on its port as well",
         %{profile: profile, policy: policy} do
      settings = %Settings{
        cilium_available: false,
        object_store_endpoint: "https://192.0.2.10",
        bao_address: "https://198.51.100.7:8200"
      }

      rules = egress(Resources.for_profile(profile, policy, settings))

      assert one_address_on("192.0.2.10/32", 443) in rules
      assert one_address_on("198.51.100.7/32", 8200) in rules
      assert length(address_rules(rules)) == 3
    end

    test "without Cilium, an object store and OpenBao inside the cluster are their namespace and nothing more",
         %{profile: profile, policy: policy} do
      settings = %Settings{
        cilium_available: false,
        object_store_endpoint: "http://minio.troupe-system.svc:9000",
        bao_address: "http://openbao.troupe-system.svc.cluster.local:8200"
      }

      rules = egress(Resources.for_profile(profile, policy, settings))

      assert namespace_rule("troupe-system", 9000) in rules
      assert namespace_rule("troupe-system", 8200) in rules
      assert address_rules(rules) == [public_addresses_on([443, 80])]
    end

    test "with Cilium, the platform's ports and addresses add nothing to the NetworkPolicy",
         %{profile: profile, policy: policy} do
      # Cilium admits the union of both policies, so an address block here would be wider
      # than the allowlist. The CiliumNetworkPolicy admits these hosts, as it did.
      settings = %Settings{
        cilium_available: true,
        object_store_endpoint: "https://objects.example.test:9000",
        bao_address: "http://10.20.0.5:8200"
      }

      resources = Resources.for_profile(profile, policy, settings)

      assert address_rules(egress(resources)) == []
      assert "objects.example.test" in fqdn_names(resources)
      assert cidrs(resources) == ["10.20.0.5/32"]
    end

    test "without Cilium, a profile's own endpoint by name on another port is that port on the public addresses",
         %{policy: policy} do
      # Issue #268: an LLM gateway on 8443 was admitted by no rule, and refused where it was
      # set up. A NetworkPolicy cannot name the host, so it is the public rule's addresses
      # on its port, as the installation's own object store on 9000 is (Decision 724).
      rules =
        [
          llm: %{"endpoint" => "https://gateway.example.test:8443/v1"},
          egress: %{"fqdns" => ["registry.example.test:5000", "pypi.example.test"]}
        ]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: false})
        |> egress()

      assert Enum.sort(address_rules(rules)) ==
               Enum.sort([
                 public_addresses_on([443, 80]),
                 public_addresses_on([8443]),
                 public_addresses_on([5000])
               ])
    end

    test "without Cilium, a profile's own endpoint at an address is that one address on its port",
         %{policy: policy} do
      rules =
        [
          llm: %{"endpoint" => "https://10.20.0.5/v1"},
          mcpServers: [
            %{"name" => "tickets", "url" => "https://192.168.1.20:8443/mcp"},
            %{"name" => "docs", "url" => "https://[fd00::5]/mcp"},
            %{"name" => "wiki", "url" => "https://203.0.113.5:9443/mcp"}
          ],
          # An address with no port is reached where a name with none is, on 443 and 80.
          egress: %{"fqdns" => ["10.1.2.3", "10.1.2.4:5432"]}
        ]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: false})
        |> egress()

      assert Enum.sort(address_rules(rules)) ==
               Enum.sort([
                 public_addresses_on([443, 80]),
                 one_address_on("10.20.0.5/32", 443),
                 one_address_on("192.168.1.20/32", 8443),
                 one_address_on("fd00::5/128", 443),
                 one_address_on("203.0.113.5/32", 9443),
                 one_address_on("10.1.2.3/32", [443, 80]),
                 one_address_on("10.1.2.4/32", 5432)
               ])
    end

    test "without Cilium, a profile's endpoint at a loopback or link-local address is admitted by nothing",
         %{policy: policy} do
      # From a pod, loopback is the pod itself, and link-local is its node's, where the
      # cloud's metadata service answers: no rule opens either, however it is spelled.
      rules =
        [
          llm: %{"endpoint" => "http://127.0.0.1:4000/v1"},
          mcpServers: [
            %{"name" => "meta", "url" => "http://169.254.169.254/latest"},
            %{"name" => "mapped", "url" => "http://[::ffff:169.254.169.254]/latest"},
            %{"name" => "local", "url" => "http://[::1]:9000/mcp"},
            %{"name" => "link", "url" => "https://[fe80::1]/mcp"}
          ],
          egress: %{"fqdns" => ["169.254.169.254:8080"]}
        ]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: false})
        |> egress()

      assert address_rules(rules) == [public_addresses_on([443, 80])]
    end

    test "without Cilium, a port the platform and the profile share is one rule",
         %{policy: policy} do
      settings = %Settings{
        cilium_available: false,
        object_store_endpoint: "https://objects.example.test:9000"
      }

      rules =
        [llm: %{"endpoint" => "https://gateway.example.test:9000/v1"}]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, settings)
        |> egress()

      assert Enum.sort(address_rules(rules)) ==
               Enum.sort([public_addresses_on([443, 80]), public_addresses_on([9000])])
    end

    test "with Cilium, a profile's own ports and addresses add nothing to the NetworkPolicy",
         %{policy: policy} do
      resources =
        [
          llm: %{"endpoint" => "https://gateway.example.test:8443/v1"},
          mcpServers: [%{"name" => "tickets", "url" => "https://10.20.0.5/mcp"}]
        ]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: true})

      assert address_rules(egress(resources)) == []
      assert "gateway.example.test" in fqdn_names(resources)
      assert cidrs(resources) == ["10.20.0.5/32"]
    end

    test "with Cilium, a profile's host at a loopback or link-local address is admitted by nothing",
         %{policy: policy} do
      # Issue #355: each became a `toCIDR` of its one address wherever the policy's
      # `allowedEgress` named it, the cloud's metadata address among them. Left out as
      # without Cilium, however it is spelled and whichever of the profile's hosts it is.
      resources =
        [
          llm: %{"endpoint" => "http://127.0.0.1:4000/v1"},
          mcpServers: [
            %{"name" => "meta", "url" => "http://169.254.169.254/"},
            %{"name" => "mapped", "url" => "http://[::ffff:169.254.169.254]/latest"},
            %{"name" => "local", "url" => "http://[::1]:9000/mcp"},
            %{"name" => "link", "url" => "https://[fe80::1]/mcp"},
            %{"name" => "tickets", "url" => "https://10.20.0.5/mcp"}
          ],
          egress: %{
            "fqdns" => ["169.254.169.254", "FE80::2", "203.0.113.5"],
            "gitHosts" => ["127.0.0.2", "github.com"]
          }
        ]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: true})

      # A public address and a private one stay that one address, and a name a name.
      assert Enum.sort(cidrs(resources)) == ["10.20.0.5/32", "203.0.113.5/32"]
      assert Enum.sort(fqdn_names(resources)) == ["github.com"]
    end

    test "without Cilium, a profile's endpoint at a cloud's metadata address is admitted by nothing",
         %{policy: policy} do
      # Issue #361: one cloud's metadata service answers at a unique-local IPv6 address and
      # another's in the shared address space, and each became a rule of its one address.
      # Another address in that space is the profile's to name, as a private one is.
      rules =
        [
          llm: %{"endpoint" => "http://100.100.100.200/latest"},
          mcpServers: [
            %{"name" => "meta", "url" => "http://[fd00:ec2::254]/latest"},
            %{"name" => "mapped", "url" => "http://[::ffff:100.100.100.200]/latest"},
            %{"name" => "nat64", "url" => "http://[64:ff9b::6464:64c8]/latest"},
            %{"name" => "self", "url" => "http://0.0.0.0:9000/mcp"},
            %{"name" => "tailnet", "url" => "https://100.101.2.3:8443/mcp"}
          ],
          egress: %{"fqdns" => ["fd00:ec2::254", "100.100.100.200:8080"]}
        ]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: false})
        |> egress()

      assert Enum.sort(address_rules(rules)) ==
               Enum.sort([
                 public_addresses_on([443, 80]),
                 one_address_on("100.101.2.3/32", 8443)
               ])
    end

    test "without Cilium, the installation's own endpoint in the shared address space is that address",
         %{profile: profile, policy: policy} do
      # The public rule no longer reaches 100.64.0.0/10, so an object store there is admitted
      # as an object store at a private address is (Decision 724).
      settings = %Settings{
        cilium_available: false,
        object_store_endpoint: "https://100.118.2.3"
      }

      rules = profile |> Resources.for_profile(policy, settings) |> egress()
      assert one_address_on("100.118.2.3/32", 443) in address_rules(rules)
    end

    test "with Cilium, a name whose answer is link-local or a metadata address is not reached",
         %{policy: policy} do
      # Issue #361: a `toFQDNs` rule admits whatever address the DNS answer carries, so a
      # name in `allowedEgress` pointed at the node's metadata service reached it. The deny
      # is taken before any allow, of this policy or another, whatever the name.
      resources =
        [
          egress: %{"fqdns" => ["metadata.example.test"]},
          mcpServers: [%{"name" => "meta", "url" => "http://[fd00:ec2::254]/latest"}],
          llm: %{"endpoint" => "http://100.100.100.200/latest"}
        ]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: true})

      assert "metadata.example.test" in fqdn_names(resources)
      assert cidrs(resources) == []

      # The node's DNS cache, where a cluster runs one at its usual link-local address, is
      # left out of the deny, so an installation's own policy admitting it still does. The
      # v4 blocks are denied as NAT64 spells them too, which a DNS64 resolver answers with
      # (issue #588).
      assert denied(resources) == [
               %{"cidr" => "169.254.0.0/16", "except" => ["169.254.20.10/32"]},
               %{"cidr" => "fe80::/10"},
               %{"cidr" => "fd00:ec2::254/128"},
               %{"cidr" => "100.100.100.200/32"},
               %{"cidr" => "64:ff9b::a9fe:0/112"},
               %{"cidr" => "64:ff9b::6464:64c8/128"}
             ]
    end

    test "with Cilium, a profile that names nothing is denied the same",
         %{policy: policy} do
      resources =
        [llm: nil, mcpServers: [], egress: %{}]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: true})

      assert Enum.map(denied(resources), & &1["cidr"]) ==
               ["169.254.0.0/16", "fe80::/10", "fd00:ec2::254/128", "100.100.100.200/32"] ++
                 ["64:ff9b::a9fe:0/112", "64:ff9b::6464:64c8/128"]
    end

    test "with Cilium, the installation's own endpoint at a link-local address stays reached",
         %{profile: profile, policy: policy} do
      # OpenBao and the object store are the installation's choice (Decision 758), and the
      # deny would take back the `toCIDR` that admits them.
      settings = %Settings{
        cilium_available: true,
        bao_address: "http://169.254.7.7:8200",
        object_store_endpoint: "http://[fd00:ec2::254]:9000"
      }

      resources = Resources.for_profile(profile, policy, settings)

      assert Enum.sort(cidrs(resources)) == ["169.254.7.7/32", "fd00:ec2::254/128"]

      assert denied(resources) == [
               %{
                 "cidr" => "169.254.0.0/16",
                 "except" => ["169.254.20.10/32", "169.254.7.7/32"]
               },
               %{"cidr" => "fe80::/10"},
               %{"cidr" => "100.100.100.200/32"},
               %{"cidr" => "64:ff9b::a9fe:0/112"},
               %{"cidr" => "64:ff9b::6464:64c8/128"}
             ]
    end

    test "DNS is the cluster's resolver in kube-system, and nothing that merely carries its label",
         %{resources: resources} do
      rules = get_in(find(resources, "NetworkPolicy", "troupe-w-dev"), ["spec", "egress"])
      dns = Enum.filter(rules, fn rule -> Enum.any?(rule["ports"], &(&1["port"] == 53)) end)

      assert dns == [
               %{
                 "to" => [
                   %{
                     "namespaceSelector" => %{
                       "matchLabels" => %{"kubernetes.io/metadata.name" => "kube-system"}
                     },
                     "podSelector" => %{"matchLabels" => %{"k8s-app" => "kube-dns"}}
                   }
                 ],
                 "ports" => [
                   %{"protocol" => "UDP", "port" => 53},
                   %{"protocol" => "TCP", "port" => 53}
                 ]
               }
             ]
    end

    test "Cilium proxies DNS, which is how the FQDN rules learn an address at all",
         %{profile: profile, policy: policy} do
      [cilium] =
        profile
        |> Resources.for_profile(policy, %Settings{cilium_available: true})
        |> all("CiliumNetworkPolicy")

      # In a namespaced CiliumNetworkPolicy an endpoint selector without the namespace
      # label means the policy's own namespace, where no resolver runs; and without a
      # `dns` rule no lookup passes through the proxy, so `toFQDNs` never learns an address.
      assert [
               %{
                 "toEndpoints" => [
                   %{
                     "matchLabels" => %{
                       "k8s:io.kubernetes.pod.namespace" => "kube-system",
                       "k8s:k8s-app" => "kube-dns"
                     }
                   }
                 ],
                 "toPorts" => [
                   %{
                     "ports" => [%{"port" => "53", "protocol" => "ANY"}],
                     "rules" => %{"dns" => [%{"matchPattern" => "*"}]}
                   }
                 ]
               },
               %{"toFQDNs" => [_ | _]}
             ] = get_in(cilium, ["spec", "egress"])
    end

    test "a profile that names no host gets DNS and no FQDN rule", %{policy: policy} do
      resources =
        [llm: nil, mcpServers: [], egress: %{}]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: true})

      [cilium] = all(resources, "CiliumNetworkPolicy")
      assert [dns] = get_in(cilium, ["spec", "egress"])
      assert Map.has_key?(dns, "toEndpoints")
    end

    test "a model gateway or MCP server inside the cluster is its namespace and port",
         %{policy: policy} do
      # A `.svc` name resolves to a Service address, which an FQDN rule cannot follow to
      # the pod behind it, so these are reached the way OpenBao and object storage are.
      resources =
        [
          llm: %{"endpoint" => "http://gateway.llm.svc:4000/v1"},
          mcpServers: [%{"name" => "docs", "url" => "http://docs.mcp.svc.cluster.local/mcp"}]
        ]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: true})

      rules = get_in(find(resources, "NetworkPolicy", "troupe-w-dev"), ["spec", "egress"])

      assert namespace_rule("llm", 4000) in rules
      assert namespace_rule("mcp", 80) in rules
      assert namespace_rule("troupe-system", 8200) in rules
      assert namespace_rule("troupe-system", 9000) in rules
    end

    test "with Cilium, an object store and OpenBao outside the cluster are admitted by name",
         %{profile: profile, policy: policy} do
      # A worker reads every sealed segment from the one and takes every session key from
      # the other. With Cilium nothing else admits a host outside the cluster, so an
      # installation whose object store was a hosted S3 service activated no session at
      # all: each restore waited for a connection the policy had dropped.
      settings = %Settings{
        cilium_available: true,
        object_store_endpoint: "https://objects.example.test",
        # An explicit port changes nothing: an FQDN rule with no ports admits them all.
        bao_address: "https://bao.example.test:8200"
      }

      resources = Resources.for_profile(profile, policy, settings)
      names = fqdn_names(resources)

      assert "objects.example.test" in names
      assert "bao.example.test" in names
      assert names == Enum.uniq(names)

      # The platform's, not the profile's: the profile's allowlist is what the plane shows
      # and admission checks, and it is unchanged.
      assert Enum.sort(names) ==
               Enum.sort(
                 Profile.egress_destinations(profile) ++
                   ["objects.example.test", "bao.example.test"]
               )

      # And neither becomes a namespace rule, which would name a namespace that is not there.
      rules = get_in(find(resources, "NetworkPolicy", "troupe-w-dev"), ["spec", "egress"])
      refute namespace_rule("troupe-system", 8200) in rules
      refute namespace_rule("troupe-system", 443) in rules
    end

    test "a platform host the profile also names is admitted once", %{policy: policy} do
      resources =
        [egress: %{"fqdns" => ["objects.example.test"]}]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{
          cilium_available: true,
          object_store_endpoint: "http://objects.example.test:9000"
        })

      assert Enum.count(fqdn_names(resources), &(&1 == "objects.example.test")) == 1
    end

    test "with Cilium, an object store and OpenBao given by address are admitted by address",
         %{profile: profile, policy: policy} do
      # Cilium learns the addresses of a `matchName` from the DNS answers it proxies, and
      # nothing looks an address up, so an address written as a name admitted nothing: a
      # worker whose object store was `http://192.0.2.10:9000` restored no session.
      settings = %Settings{
        cilium_available: true,
        object_store_endpoint: "http://192.0.2.10:9000",
        bao_address: "https://[2001:db8::7]:8200"
      }

      resources = Resources.for_profile(profile, policy, settings)

      assert Enum.sort(cidrs(resources)) == ["192.0.2.10/32", "2001:db8::7/128"]
      assert Enum.sort(fqdn_names(resources)) == Enum.sort(Profile.egress_destinations(profile))

      # Not a namespace either: an address names no Service.
      rules = get_in(find(resources, "NetworkPolicy", "troupe-w-dev"), ["spec", "egress"])
      refute namespace_rule("troupe-system", 9000) in rules
      refute namespace_rule("troupe-system", 8200) in rules
    end

    test "an address the profile names is admitted by address, and a name stays a name",
         %{policy: policy} do
      resources =
        [
          llm: %{"endpoint" => "http://198.51.100.20:4000/v1"},
          egress: %{"fqdns" => ["203.0.113.5", "2001:DB8:0::9"], "gitHosts" => ["github.com"]}
        ]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: true})

      # Written the way Cilium and anyone reading the policy will compare them: one
      # address, in its shortest form.
      assert Enum.sort(cidrs(resources)) ==
               ["198.51.100.20/32", "2001:db8::9/128", "203.0.113.5/32"]

      names = fqdn_names(resources)
      assert "github.com" in names
      assert "mcp.internal.test" in names
      refute Enum.any?(names, &(&1 =~ ~r/^[\d.]+$/ or &1 =~ ":"))
    end

    # A `matchName` that carried the port admitted nothing, so a port in an entry worked
    # without Cilium only. Now the same entry is the host on that port in both modes.
    test "an egress.fqdns entry with a port is that host on that port, with Cilium as without",
         %{policy: policy} do
      profile =
        [
          egress: %{
            "fqdns" => ["registry.example.test:5000", "10.1.2.4:5432", "[fd00::5]:8443", "pypi.example.test"],
            "gitHosts" => []
          }
        ]
        |> profile()
        |> Profile.from_resource()

      with_cilium = Resources.for_profile(profile, policy, %Settings{cilium_available: true})
      [cilium] = all(with_cilium, "CiliumNetworkPolicy")
      rules = get_in(cilium, ["spec", "egress"])

      assert %{
               "toFQDNs" => [%{"matchName" => "registry.example.test"}],
               "toPorts" => [%{"ports" => [%{"port" => "5000", "protocol" => "TCP"}]}]
             } in rules

      assert %{
               "toCIDR" => ["10.1.2.4/32"],
               "toPorts" => [%{"ports" => [%{"port" => "5432", "protocol" => "TCP"}]}]
             } in rules

      assert %{
               "toCIDR" => ["fd00::5/128"],
               "toPorts" => [%{"ports" => [%{"port" => "8443", "protocol" => "TCP"}]}]
             } in rules

      # A name with no port is admitted on any, as before, and no name carries a port.
      assert "pypi.example.test" in fqdn_names(with_cilium)
      refute Enum.any?(fqdn_names(with_cilium), &String.contains?(&1, ":"))
      refute Enum.any?(rules, &(is_nil(&1["toPorts"]) and "10.1.2.4/32" in (&1["toCIDR"] || [])))

      # Without Cilium: the public rule's addresses on the name's port, and the address on
      # its own.
      without =
        profile
        |> Resources.for_profile(policy, %Settings{cilium_available: false})
        |> egress()
        |> address_rules()

      assert public_addresses_on([5000]) in without
      assert one_address_on("10.1.2.4/32", 5432) in without
      assert one_address_on("fd00::5/128", 8443) in without
    end

    test "an object store and OpenBao inside the cluster stay their namespace, with no FQDN rule",
         %{profile: profile, policy: policy} do
      # The chart's defaults. A `.svc` name resolves to a Service address, which an FQDN rule
      # cannot follow to the pod behind it, so naming one there would admit nothing.
      settings = %Settings{
        cilium_available: true,
        object_store_endpoint: "http://minio.troupe-system.svc:9000",
        bao_address: "http://openbao.troupe-system.svc.cluster.local:8200"
      }

      resources = Resources.for_profile(profile, policy, settings)

      assert Enum.sort(fqdn_names(resources)) == Enum.sort(Profile.egress_destinations(profile))

      rules = get_in(find(resources, "NetworkPolicy", "troupe-w-dev"), ["spec", "egress"])
      assert namespace_rule("troupe-system", 9000) in rules
      assert namespace_rule("troupe-system", 8200) in rules
    end

    test "egress by hostname is reported only where the CiliumNetworkPolicy was written and applied",
         %{profile: profile, policy: policy} do
      # The plane shows this per profile and has no other way to know it, so each case is
      # pinned: a `True` here is a guarantee the console will claim.
      without = Resources.for_profile(profile, policy, %Settings{cilium_available: false})

      assert {false, "NoCilium", message} = Resources.egress_by_hostname(without, [])
      assert message =~ "checked at admission"
      assert message =~ "any public host on 443 and 80"

      with_cilium = Resources.for_profile(profile, policy, %Settings{cilium_available: true})
      assert {true, "CiliumFQDN", _message} = Resources.egress_by_hostname(with_cilium, [])

      # `ciliumAvailable: true` on a cluster without Cilium: the NetworkPolicy applies and
      # the CiliumNetworkPolicy is refused, so there are no rules by hostname to speak of.
      failed = all(with_cilium, "CiliumNetworkPolicy")

      assert {false, "CiliumPolicyNotApplied", _message} =
               Resources.egress_by_hostname(with_cilium, failed)

      # Any other failure is `Ready`'s business and leaves the FQDN rules standing.
      other = all(with_cilium, "PodDisruptionBudget")
      assert {true, "CiliumFQDN", _message} = Resources.egress_by_hostname(with_cilium, other)
    end

    test "a wildcard in the profile's egress becomes a pattern, and an exact name stays a name",
         %{policy: policy} do
      resources =
        [egress: %{"fqdns" => ["*.anthropic.com"], "gitHosts" => ["github.com"]}]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: true})

      [cilium] = all(resources, "CiliumNetworkPolicy")
      selectors = cilium |> get_in(["spec", "egress"]) |> Enum.flat_map(&(&1["toFQDNs"] || []))

      assert %{"matchPattern" => "*.anthropic.com"} in selectors
      assert %{"matchName" => "github.com"} in selectors

      # `matchName` takes a star literally, and no DNS answer ever carries one, so a
      # wildcard rendered that way is a rule that allows nothing.
      refute Enum.any?(selectors, &String.contains?(&1["matchName"] || "", "*"))
    end

    # The policy check refuses such a profile before anything is rendered. This is the
    # renderer's own fence, for whatever path reaches it: a bare `*` as a `matchPattern` is
    # every name, and `**.` any number of labels.
    test "no matchPattern is written that the policy check would refuse, whatever the profile holds",
         %{policy: policy} do
      resources =
        [egress: %{"fqdns" => refused_patterns() ++ accepted_patterns(), "gitHosts" => []}]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, %Settings{cilium_available: true})

      [cilium] = all(resources, "CiliumNetworkPolicy")
      selectors = cilium |> get_in(["spec", "egress"]) |> Enum.flat_map(&(&1["toFQDNs"] || []))
      written = Enum.flat_map(selectors, &List.wrap(&1["matchPattern"] || &1["matchName"]))

      for entry <- refused_patterns(), do: refute(entry in written, entry)
      for entry <- written, do: assert(Policy.pattern?(entry), entry)
      for entry <- accepted_patterns(), do: assert(entry in written, entry)
      assert %{"matchPattern" => "*.a.example.com"} in selectors
    end
  end

  describe "MCP servers" do
    setup %{policy: policy, settings: settings} do
      servers = [
        %{
          "name" => "tickets",
          "url" => "https://mcp.internal.test/tickets",
          "secretRef" => %{"name" => "troupe-mcp-tickets", "key" => "token"}
        },
        %{"name" => "docs", "url" => "https://mcp.internal.test/docs", "timeoutMs" => 5000}
      ]

      resources =
        [mcpServers: servers]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, settings)

      %{env: container(resources)["env"]}
    end

    test "the pod is told its servers from the spec, before any bundle arrives", %{env: env} do
      value = Enum.find(env, &(&1["name"] == "TROUPE_MCP_SERVERS"))["value"]

      # The same shape `Troupe.MCP.Server.from_config/1` reads from a bundle push. The
      # server without a Secret carries no `credential_ref`, and fields the spec left
      # out are absent rather than null.
      assert Jason.decode!(value) == [
               %{
                 "name" => "tickets",
                 "url" => "https://mcp.internal.test/tickets",
                 "credential_ref" => "TROUPE_MCP_TICKETS_TOKEN"
               },
               %{
                 "name" => "docs",
                 "url" => "https://mcp.internal.test/docs",
                 "timeout_ms" => 5000
               }
             ]
    end

    test "a credential arrives from its Secret, under the name the list promised, and optionally",
         %{env: env} do
      token = Enum.find(env, &(&1["name"] == "TROUPE_MCP_TICKETS_TOKEN"))

      assert get_in(token, ["valueFrom", "secretKeyRef"]) == %{
               "name" => "troupe-mcp-tickets",
               "key" => "token",
               "optional" => true
             }

      refute Map.has_key?(token, "value")

      # A server without a Secret gets no variable at all.
      refute Enum.find(env, &(&1["name"] == "TROUPE_MCP_DOCS_TOKEN"))
    end

    test "a declared credentialRef names the variable instead of the convention",
         %{policy: policy, settings: settings} do
      server = %{
        "name" => "jira",
        "url" => "https://mcp.internal.test/jira",
        "credentialRef" => "JIRA_MCP_TOKEN",
        "secretRef" => %{"name" => "troupe-mcp-jira"}
      }

      env =
        [mcpServers: [server]]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, settings)
        |> container()
        |> Map.fetch!("env")

      assert %{
               "valueFrom" => %{
                 "secretKeyRef" => %{"name" => "troupe-mcp-jira", "key" => "token"}
               }
             } =
               Enum.find(env, &(&1["name"] == "JIRA_MCP_TOKEN"))

      refute Enum.find(env, &(&1["name"] == "TROUPE_MCP_JIRA_TOKEN"))

      assert [%{"credential_ref" => "JIRA_MCP_TOKEN"}] =
               Jason.decode!(Enum.find(env, &(&1["name"] == "TROUPE_MCP_SERVERS"))["value"])
    end

    # Before its first bundle, a pod reads a server with no mode as one it calls as the
    # profile, with no credential. One it calls as the session's owner says so, with the
    # slot the owner's credential is in, as a bundle would.
    test "a server called with the session owner's credential is marked so, with its slot",
         %{policy: policy, settings: settings} do
      server = %{
        "name" => "jira",
        "url" => "https://mcp.internal.test/jira",
        "credentialMode" => "person",
        "credentialSlot" => "jira-cloud"
      }

      env =
        [mcpServers: [server]]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, settings)
        |> container()
        |> Map.fetch!("env")

      assert [config] =
               Jason.decode!(Enum.find(env, &(&1["name"] == "TROUPE_MCP_SERVERS"))["value"])

      assert config == %{
               "name" => "jira",
               "url" => "https://mcp.internal.test/jira",
               "credential_mode" => "person",
               "credential_ref" => "jira-cloud"
             }

      worker = Server.from_config(config)
      assert worker.credential_mode == :person
      assert Server.slot(worker) == "jira-cloud"

      # Nothing to mount: the value is the owner's, in the key manager.
      refute Enum.find(env, &(&1["name"] == "TROUPE_MCP_JIRA_TOKEN"))
    end

    test "a profile without MCP servers says nothing about them", %{
      policy: policy,
      settings: settings
    } do
      env =
        [mcpServers: []]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, settings)
        |> container()
        |> Map.fetch!("env")

      refute Enum.find(env, &String.starts_with?(&1["name"], "TROUPE_MCP_"))
    end
  end

  # The profile's own identity at a server its bundle calls with client credentials
  # (Decision 747): no Secret, and a file the kubelet replaces in place.
  describe "MCP identities" do
    setup %{policy: policy, settings: settings} do
      identity = %{
        "server" => "jira",
        "clientId" => "client-dev",
        "scope" => "api://jira/.default",
        "tokenUrl" => "https://login.internal.test/token",
        "transitKey" => "troupe-w-dev.jira",
        "keyVersion" => 2,
        "certificateThumbprint" => String.duplicate("A", 43)
      }

      server = %{
        "name" => "jira",
        "url" => "https://mcp.internal.test/jira",
        "credentialMode" => "client_credentials"
      }

      resources =
        [mcpServers: [server], mcpIdentities: [identity]]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, settings)

      %{resources: resources, identity: identity}
    end

    test "reach the pod as a file from a ConfigMap, which holds nothing secret", context do
      config_map = find(context.resources, "ConfigMap", Names.mcp_identities())

      assert [entry] = Jason.decode!(config_map["data"]["identities.json"])
      assert entry == Map.put(context.identity, "algorithm", "RS256")

      pod = pod_spec(context.resources)
      worker = container(context.resources)

      volume = %{"name" => "mcp-identities", "configMap" => %{"name" => "troupe-mcp-identities"}}
      assert volume in pod["volumes"]

      # The directory, not the file: a `subPath` mount is never updated, and the point is
      # that a rotation reaches a running pod.
      mount = %{
        "name" => "mcp-identities",
        "mountPath" => "/etc/troupe/mcp-identities",
        "readOnly" => true
      }

      assert mount in worker["volumeMounts"]
      refute Enum.any?(worker["volumeMounts"], &Map.has_key?(&1, "subPath"))

      path = %{
        "name" => "TROUPE_MCP_IDENTITIES_PATH",
        "value" => "/etc/troupe/mcp-identities/identities.json"
      }

      assert path in worker["env"]
    end

    test "a subject of the identity's own reaches the pod's file with it", context do
      with_subject = Map.put(context.identity, "subject", "sys-dev")

      config_map =
        [mcpIdentities: [with_subject]]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(context.policy, context.settings)
        |> find("ConfigMap", Names.mcp_identities())

      assert [entry] = Jason.decode!(config_map["data"]["identities.json"])
      assert entry == Map.put(with_subject, "algorithm", "RS256")
    end

    test "the server is marked, and has no Secret and no variable", context do
      env = container(context.resources)["env"]

      assert [%{"name" => "jira", "credential_mode" => "client_credentials"} = server] =
               Jason.decode!(Enum.find(env, &(&1["name"] == "TROUPE_MCP_SERVERS"))["value"])

      refute Map.has_key?(server, "credential_ref")
      refute Enum.find(env, &(&1["name"] == "TROUPE_MCP_JIRA_TOKEN"))
      # Not told who a turn is for unless the entry says so, and so not replaced for it.
      refute Map.has_key?(server, "acting_for")
    end

    test "a server told who a turn is for says so to the pod", context do
      env =
        [
          mcpServers: [
            %{
              "name" => "jira",
              "url" => "https://mcp.internal.test/jira",
              "credentialMode" => "client_credentials",
              "actingFor" => true
            }
          ],
          mcpIdentities: [context.identity]
        ]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(context.policy, context.settings)
        |> then(&container(&1)["env"])

      assert [%{"name" => "jira", "acting_for" => true} = config] =
               Jason.decode!(Enum.find(env, &(&1["name"] == "TROUPE_MCP_SERVERS"))["value"])

      assert Server.from_config(config).acting_for
    end

    test "a change of identity changes the ConfigMap and not the pod template", context do
      rotated =
        [
          mcpServers: [
            %{
              "name" => "jira",
              "url" => "https://mcp.internal.test/jira",
              "credentialMode" => "client_credentials"
            }
          ],
          mcpIdentities: [
            Map.merge(context.identity, %{
              "keyVersion" => 3,
              "certificateThumbprint" => String.duplicate("B", 43)
            })
          ]
        ]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(context.policy, context.settings)

      template = &get_in(find(&1, "StatefulSet", "troupe-w-dev"), ["spec", "template"])
      config_map = &find(&1, "ConfigMap", Names.mcp_identities())

      assert template.(rotated) == template.(context.resources)
      refute config_map.(rotated) == config_map.(context.resources)
    end

    test "the token endpoint is egress", context do
      profile = Profile.from_resource(profile(mcpIdentities: [context.identity]))
      assert "login.internal.test" in Profile.egress_destinations(profile)
    end

    test "a profile without identities has no ConfigMap, volume or variable", context do
      resources =
        profile()
        |> Profile.from_resource()
        |> Resources.for_profile(context.policy, context.settings)

      refute find(resources, "ConfigMap", Names.mcp_identities())
      refute Enum.any?(pod_spec(resources)["volumes"], &(&1["name"] == "mcp-identities"))
      refute Enum.find(container(resources)["env"], &(&1["name"] == "TROUPE_MCP_IDENTITIES_PATH"))
    end
  end

  # The CA of the plane's control certificate, which a pod's link trusts for the control
  # port and nothing else: copied into the worker namespace, since a pod mounts only what
  # its own namespace has, and only the CA, never the plane's key.
  describe "the plane's CA" do
    setup %{policy: policy} do
      ca = ca_pem()

      settings = %Settings{plane_ca_path: "/etc/troupe/plane-control-ca/ca.crt", plane_ca: ca}
      resources = profile() |> Profile.from_resource() |> Resources.for_profile(policy, settings)

      %{resources: resources, ca: ca, ca_settings: settings}
    end

    test "reaches the namespace as a ConfigMap holding ca.crt and nothing else", context do
      config_map = find(context.resources, "ConfigMap", Names.plane_ca())

      assert config_map["metadata"]["namespace"] == "troupe-w-dev"
      assert config_map["data"] == %{"ca.crt" => context.ca}
      assert config_map["metadata"]["labels"]["troupe.dev/managed"] == "operator"
    end

    test "is mounted read-only as a directory, and the link is told where", context do
      pod = pod_spec(context.resources)
      worker = container(context.resources)

      # Optional, so a pod made before the CA could be read still starts and says why it
      # does not dial; the directory and not the file, so a renewed CA reaches it.
      volume = %{
        "name" => "plane-ca",
        "configMap" => %{"name" => "troupe-plane-ca", "optional" => true}
      }

      assert volume in pod["volumes"]

      mount = %{"name" => "plane-ca", "mountPath" => "/etc/troupe/plane-ca", "readOnly" => true}
      assert mount in worker["volumeMounts"]
      refute Enum.any?(worker["volumeMounts"], &Map.has_key?(&1, "subPath"))

      assert %{"name" => "TROUPE_PLANE_CA_PATH", "value" => "/etc/troupe/plane-ca/ca.crt"} in worker[
               "env"
             ]

      # And it dials the control Service by the name its certificate carries; no other
      # name is given to check it against.
      assert %{
               "name" => "TROUPE_PLANE_CONTROL",
               "value" => "troupe-plane-control.troupe-system.svc:4001"
             } in worker["env"]

      refute Enum.find(worker["env"], &(&1["name"] == "TROUPE_PLANE_SERVER_NAME"))
    end

    test "a renewed CA changes the ConfigMap and not the pod template", context do
      renewed =
        profile()
        |> Profile.from_resource()
        |> Resources.for_profile(context.policy, %{context.ca_settings | plane_ca: ca_pem()})

      template = &get_in(find(&1, "StatefulSet", "troupe-w-dev"), ["spec", "template"])
      config_map = &find(&1, "ConfigMap", Names.plane_ca())

      assert template.(renewed) == template.(context.resources)
      refute config_map.(renewed) == config_map.(context.resources)
    end

    test "a pass that could not read it writes no ConfigMap and changes no pod", context do
      unread =
        profile()
        |> Profile.from_resource()
        |> Resources.for_profile(context.policy, %{context.ca_settings | plane_ca: nil})

      refute find(unread, "ConfigMap", Names.plane_ca())

      assert get_in(find(unread, "StatefulSet", "troupe-w-dev"), ["spec", "template"]) ==
               get_in(find(context.resources, "StatefulSet", "troupe-w-dev"), ["spec", "template"])
    end

    test "an installation that gives pods none has no ConfigMap, volume or variable", context do
      resources =
        profile()
        |> Profile.from_resource()
        |> Resources.for_profile(context.policy, %Settings{})

      refute find(resources, "ConfigMap", Names.plane_ca())
      refute Enum.any?(pod_spec(resources)["volumes"], &(&1["name"] == "plane-ca"))
      refute Enum.find(container(resources)["env"], &(&1["name"] == "TROUPE_PLANE_CA_PATH"))
    end
  end

  # A gateway streaming a response says nothing of its cost, and a pod has no catalog, so
  # without these a profile's models cost nothing on the ledger (#160, Decision 689).
  describe "model prices" do
    test "reach the pod as models.prices, in the config's own names", %{
      policy: policy,
      settings: settings
    } do
      llm = %{
        "endpoint" => "https://llm.internal.test/v1",
        "secretRef" => %{"name" => "llm-credentials", "key" => "api-key"},
        "prices" => %{
          "qwen3-235b" => %{"input" => 0.2, "output" => 0.6, "cacheRead" => 0.05},
          "glm-5.2" => %{"input" => 1, "output" => 3}
        }
      }

      env =
        [llm: llm]
        |> profile()
        |> Profile.from_resource()
        |> Resources.for_profile(policy, settings)
        |> container()
        |> Map.fetch!("env")

      # Sorted, so the same prices are the same value on every reconcile and roll nothing.
      assert Enum.find(env, &(&1["name"] == "TROUPE_MODEL_PRICES"))["value"] ==
               ~s|{"glm-5.2":{"input":1,"output":3},"qwen3-235b":{"input":0.2,"output":0.6,"cache_read":0.05}}|
    end

    test "are not mentioned by a profile that has none", %{resources: resources} do
      refute Enum.find(container(resources)["env"], &(&1["name"] == "TROUPE_MODEL_PRICES"))
    end
  end

  # Issue #658: the plane and the resource's schema now refuse an `llm` field without
  # `llm.endpoint`, rather than letting the operator drop it. What a profile with an
  # endpoint gives its pods is the same as before, every provider type through it, and an
  # absent provider is still openai.
  describe "the model settings a pod is given" do
    test "a profile with an endpoint gives all of them, its provider among them", %{
      policy: policy,
      settings: settings
    } do
      llm = %{
        "endpoint" => "https://generativelanguage.googleapis.com/v1beta/openai",
        "provider" => "gemini",
        "model" => "gemini-2.5-pro",
        "smallModel" => "gemini-2.5-flash",
        "secretRef" => %{"name" => "llm-credentials", "key" => "api-key"}
      }

      env = llm_env([llm: llm], policy, settings)

      assert env["TROUPE_BASE_URL"] == "https://generativelanguage.googleapis.com/v1beta/openai"
      assert env["TROUPE_PROVIDER"] == "gemini"
      assert env["TROUPE_MODEL"] == "gemini-2.5-pro"
      assert env["TROUPE_SMALL_MODEL"] == "gemini-2.5-flash"

      assert env["TROUPE_API_KEY"] == %{
               "secretKeyRef" => %{"name" => "llm-credentials", "key" => "api-key"}
             }

      without = llm_env([llm: Map.delete(llm, "provider")], policy, settings)
      assert without["TROUPE_PROVIDER"] == "openai"
    end

    test "a profile with no llm settings gives none", %{policy: policy, settings: settings} do
      env = llm_env([llm: nil], policy, settings)
      names = ~w(TROUPE_BASE_URL TROUPE_PROVIDER TROUPE_MODEL TROUPE_SMALL_MODEL TROUPE_API_KEY)

      for name <- names, do: refute(Map.has_key?(env, name), name)
    end

    # #1080: the profile's output cap is the pods' `max_tokens`; absent, they ask for the
    # harness's default and are given no variable for it.
    test "a profile's llm.maxTokens is the pods' TROUPE_MAX_TOKENS", %{
      policy: policy,
      settings: settings
    } do
      llm = %{"endpoint" => "https://llm-gw.example.test/v1", "model" => "glm-5.2"}

      assert llm_env([llm: Map.put(llm, "maxTokens", 32_000)], policy, settings)["TROUPE_MAX_TOKENS"] ==
               "32000"

      refute Map.has_key?(llm_env([llm: llm], policy, settings), "TROUPE_MAX_TOKENS")
    end

    test "a profile's llm.maxEffort is the pods' TROUPE_MAX_EFFORT", %{
      policy: policy,
      settings: settings
    } do
      llm = %{"endpoint" => "https://llm-gw.example.test/v1", "model" => "glm-5.2"}

      assert llm_env([llm: Map.put(llm, "maxEffort", "medium")], policy, settings)["TROUPE_MAX_EFFORT"] ==
               "medium"

      refute Map.has_key?(llm_env([llm: llm], policy, settings), "TROUPE_MAX_EFFORT")
    end
  end

  # The pod's model variables, by name: a value, or where a secret one comes from.
  defp llm_env(overrides, policy, settings) do
    overrides
    |> profile()
    |> Profile.from_resource()
    |> Resources.for_profile(policy, settings)
    |> container()
    |> Map.fetch!("env")
    |> Map.new(&{&1["name"], &1["value"] || &1["valueFrom"]})
  end

  test "scaling the profile changes how many pods are addressed", %{
    policy: policy,
    settings: settings
  } do
    resources =
      [replicas: 1]
      |> profile()
      |> Profile.from_resource()
      |> Resources.for_profile(policy, settings)

    assert length(all(resources, "Ingress")) == 1
    assert find(resources, "Ingress", "dev-0")
    refute find(resources, "Ingress", "dev-1")
    assert get_in(find(resources, "StatefulSet", "troupe-w-dev"), ["spec", "replicas"]) == 1
  end

  defp pod_spec(resources) do
    get_in(find(resources, "StatefulSet", "troupe-w-dev"), ["spec", "template", "spec"])
  end

  defp container(resources), do: hd(pod_spec(resources)["containers"])

  defp pod_security(resources) do
    resources
    |> find("Namespace", "troupe-w-dev")
    |> get_in(["metadata", "labels"])
    |> Map.filter(fn {key, _level} -> String.starts_with?(key, "pod-security.kubernetes.io/") end)
  end

  # A CA certificate of its own each time, as PEM, the way `Settings.with_plane_ca/1`
  # writes one out.
  defp ca_pem do
    %{cert: der} =
      :public_key.pkix_test_root_cert(~c"troupe-plane-control-ca", [
        {:key, {:namedCurve, :secp256r1}}
      ])

    :public_key.pem_encode([{:Certificate, der, :not_encrypted}])
  end

  # Every exact name the CiliumNetworkPolicy admits, in the order it lists them.
  defp fqdn_names(resources) do
    [cilium] = all(resources, "CiliumNetworkPolicy")

    cilium
    |> get_in(["spec", "egress"])
    |> Enum.flat_map(&(&1["toFQDNs"] || []))
    |> Enum.flat_map(&List.wrap(&1["matchName"]))
  end

  # And every address block it admits.
  defp cidrs(resources) do
    [cilium] = all(resources, "CiliumNetworkPolicy")
    cilium |> get_in(["spec", "egress"]) |> Enum.flat_map(&(&1["toCIDR"] || []))
  end

  # And every block it denies, whatever else admits it.
  defp denied(resources) do
    [cilium] = all(resources, "CiliumNetworkPolicy")
    cilium |> get_in(["spec", "egressDeny"]) |> Enum.flat_map(&(&1["toCIDRSet"] || []))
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

  defp egress(resources) do
    get_in(find(resources, "NetworkPolicy", "troupe-w-dev"), ["spec", "egress"])
  end

  # The NetworkPolicy's egress rules that admit by address rather than by namespace.
  defp address_rules(rules) do
    Enum.filter(rules, fn rule -> Enum.any?(rule["to"], &Map.has_key?(&1, "ipBlock")) end)
  end

  # The public rule's addresses, on the given ports.
  defp public_addresses_on(ports) do
    %{
      "to" => [
        %{
          "ipBlock" => %{
            "cidr" => "0.0.0.0/0",
            "except" => [
              "10.0.0.0/8",
              "172.16.0.0/12",
              "192.168.0.0/16",
              "169.254.0.0/16",
              "100.64.0.0/10"
            ]
          }
        }
      ],
      "ports" => Enum.map(ports, &%{"protocol" => "TCP", "port" => &1})
    }
  end

  defp one_address_on(cidr, ports) do
    %{
      "to" => [%{"ipBlock" => %{"cidr" => cidr}}],
      "ports" => ports |> List.wrap() |> Enum.map(&%{"protocol" => "TCP", "port" => &1})
    }
  end
end
