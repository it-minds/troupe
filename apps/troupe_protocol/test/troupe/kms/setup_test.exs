defmodule Troupe.KMS.SetupTest do
  @moduledoc """
  The chart's OpenBao setup, against the development OpenBao (#1483).

  Every name a run writes is its own: the engines, the auth mounts, the roles and the
  policies carry the run's number, since the development OpenBao is shared and is not
  rolled back, and each is taken away again when the test ends.
  """

  use ExUnit.Case, async: false

  alias Troupe.KMS.{Policy, Setup}

  @moduletag timeout: 120_000

  setup_all do
    if reachable?() do
      :ok
    else
      IO.puts(
        :stderr,
        "\nSKIPPED: no OpenBao (#{address()}). Bring one up with `scripts/dev-up`.\n"
      )

      {:ok, skip: true}
    end
  end

  setup context do
    if context[:skip] do
      :ok
    else
      run = System.unique_integer([:positive])

      names = [
        kv_mount: "kv-setup-#{run}",
        transit_mount: "transit-setup-#{run}",
        auth_path: "k8s-setup-#{run}",
        plane_role: "troupe-plane-setup-#{run}",
        namespace: "troupe-system",
        profiles: [{"p#{run}", ["dev", "ux"]}, {"idle#{run}", []}],
        people: [issuer: "https://plane.example.test", auth_path: "jwt-setup-#{run}"]
      ]

      plan = run |> then(&rename(Setup.plan(names), &1))

      # Kubernetes auth, with its reviewer, is the OpenBao administrator's before setup runs.
      :ok = root(:post, "/v1/sys/auth/#{names[:auth_path]}", %{"type" => "kubernetes"})

      on_exit(fn ->
        for path <- [names[:auth_path], names[:people][:auth_path]],
            do: root(:delete, "/v1/sys/auth/#{path}", nil)

        for path <- [names[:kv_mount], names[:transit_mount]],
            do: root(:delete, "/v1/sys/mounts/#{path}", nil)

        for policy <- policy_names(plan), do: root(:delete, "/v1/sys/policies/acl/#{policy}", nil)
      end)

      %{run: run, names: names, plan: plan}
    end
  end

  test "a first run writes every step and a second writes none", context do
    %{plan: plan, names: names} = requires_bao(context)

    assert {:ok, first} = Setup.run(plan, as_root())
    assert Enum.all?(first, &match?({_, :wrote, _}, &1)), inspect(first)

    steps = Enum.map(first, &elem(&1, 0))
    assert "engine #{names[:transit_mount]} (transit)" in steps
    assert "engine #{names[:kv_mount]} (kv)" in steps
    assert "key #{names[:transit_mount]}/keys/troupe-session-tokens" in steps
    assert "role auth/#{names[:auth_path]}/role/troupe-plane-setup-#{context.run}" in steps
    assert "role auth/#{names[:auth_path]}/role/troupe-worker-p#{context.run}" in steps
    assert "auth #{names[:people][:auth_path]} (jwt)" in steps
    refute Enum.any?(steps, &(&1 =~ "idle#{context.run}"))

    assert {:ok, second} = Setup.run(plan, as_root())
    assert Enum.all?(second, &match?({_, :unchanged, nil}, &1)), inspect(second)
    assert length(second) == length(first)

    # What was written is what the plan says.
    {:ok, key} = get("/v1/#{names[:transit_mount]}/keys/troupe-plane-signing")
    assert key["type"] == "ed25519"
    assert key["exportable"] == false

    {:ok, kv} = get("/v1/sys/mounts/#{names[:kv_mount]}")
    assert kv["options"]["version"] == "2"

    {:ok, role} = get("/v1/auth/#{names[:auth_path]}/role/troupe-worker-p#{context.run}")
    assert role["bound_service_account_namespaces"] == ["troupe-w-p#{context.run}"]

    assert role["token_policies"] == [
             "troupe-worker-p#{context.run}-s#{context.run}",
             "troupe-worker-mcp-identity-s#{context.run}"
           ]

    {:ok, person} = get("/v1/auth/#{names[:people][:auth_path]}/role/troupe-person")
    assert person["bound_audiences"] == ["troupe-kms"]
    assert person["token_policies"] == ["troupe-person-s#{context.run}"]
    refute Map.has_key?(person, "bound_issuer")

    {:ok, invite} = get("/v1/auth/#{names[:people][:auth_path]}/role/troupe-invite")
    assert invite["bound_audiences"] == ["troupe-kms-invite"]
    assert invite["claim_mappings"] == %{"invitee" => "invitee", "session" => "session"}
    assert invite["token_policies"] == ["troupe-invite-s#{context.run}"]
    assert invite["token_ttl"] == 300

    {:ok, lease} = get("/v1/auth/#{names[:people][:auth_path]}/role/troupe-lease")
    assert lease["bound_audiences"] == ["troupe-kms-lease"]
    assert lease["claim_mappings"] == %{"name" => "name", "slot" => "slot"}
    assert lease["token_policies"] == ["troupe-lease-s#{context.run}"]
    assert lease["token_ttl"] == 60

    {:ok, connect} = get("/v1/auth/#{names[:people][:auth_path]}/role/troupe-connect")
    assert connect["bound_audiences"] == ["troupe-kms-connect"]
    assert connect["token_policies"] == ["troupe-connect-s#{context.run}"]
    assert connect["token_ttl"] == 60

    # The issuer is bound where OpenBao keeps it: on the mount.
    {:ok, config} = get("/v1/auth/#{names[:people][:auth_path]}/config")
    assert config["bound_issuer"] == "https://plane.example.test"
  end

  test "a mount set up before the issuer was bound on it is written again, the role left", context do
    %{plan: plan, names: names} = requires_bao(context)
    {:ok, _} = Setup.run(plan, as_root())

    jwt = names[:people][:auth_path]
    {:ok, config} = get("/v1/auth/#{jwt}/config")

    # As a release before wrote them: the mount with no issuer, the issuer on the role,
    # where OpenBao takes it and keeps nothing of it.
    :ok =
      root(:post, "/v1/auth/#{jwt}/config", %{
        "jwt_validation_pubkeys" => config["jwt_validation_pubkeys"],
        "default_role" => "troupe-person"
      })

    :ok =
      root(
        :post,
        "/v1/auth/#{jwt}/role/troupe-person",
        plan.people.role.fields
        |> Map.put("token_policies", plan.people.role.policies)
        |> Map.put("bound_issuer", "https://plane.example.test")
      )

    {:ok, before} = get("/v1/auth/#{jwt}/config")
    assert before["bound_issuer"] in [nil, ""]

    assert {:ok, results} = Setup.run(plan, as_root())
    assert {"config auth/#{jwt}/config", :wrote, nil} in results
    assert {"role auth/#{jwt}/role/troupe-person", :unchanged, nil} in results
    assert Enum.count(results, &match?({_, :wrote, _}, &1)) == 1

    assert {:ok, %{"bound_issuer" => "https://plane.example.test"}} =
             get("/v1/auth/#{jwt}/config")
  end

  test "the person policy is left alone where the invite role cannot be written", context do
    %{plan: plan, names: names, run: run} = requires_bao(context)
    person = "troupe-person-s#{run}"
    before = ~s(path "secret/data/troupe/people/+/invited/*" {\n  capabilities = ["create"]\n}\n)
    :ok = root(:post, "/v1/sys/policies/acl/#{person}", %{"policy" => before})

    jwt = names[:people][:auth_path]

    [_, policy] =
      Regex.run(
        ~r/<<'POLICY'\n(.*)\nPOLICY\n/s,
        Policy.setup_token(Keyword.put(names, :people_auth_path, jwt))
      )

    # A setup token from a release before: it may write the person role by name and no other.
    narrow =
      String.replace(policy, "auth/#{jwt}/role/troupe-*", "auth/#{jwt}/role/troupe-person")

    token = token_of(narrow, "setup-troupe-narrow-#{run}")

    assert {:error, results} =
             Setup.run(plan, address: address(), token: token, say: fn _ -> :ok end)

    assert {_, :failed, _} = List.keyfind(results, "role auth/#{jwt}/role/troupe-invite", 0)

    assert {_, :failed, why} = List.keyfind(results, "policy #{person}", 0)
    assert why =~ "left as it was"

    assert {:ok, %{"policy" => ^before}} = get("/v1/sys/policies/acl/#{person}")
  end

  test "each step is said in one line as it is done", context do
    %{plan: plan} = requires_bao(context)
    me = self()

    {:ok, results} = Setup.run(plan, as_root(say: &send(me, {:said, &1})))

    for {step, :wrote, nil} <- results,
        do: assert_received({:said, "openbao setup: " <> ^step <> ": wrote"})
  end

  test "a policy edited by hand is put back", context do
    %{plan: plan, run: run} = requires_bao(context)
    {:ok, _} = Setup.run(plan, as_root())

    name = "troupe-plane-signing-s#{run}"

    :ok =
      root(:post, "/v1/sys/policies/acl/#{name}", %{
        "policy" => ~s(path "transit/*" { capabilities = ["read"] }\n)
      })

    assert {:ok, results} = Setup.run(plan, as_root())
    assert {"policy #{name}", :wrote, nil} in results
    assert Enum.count(results, &match?({_, :wrote, _}, &1)) == 1

    {:ok, %{"policy" => text}} = get("/v1/sys/policies/acl/#{name}")
    assert text == Enum.find(plan.policies, &(&1.name == name)).text
  end

  test "a role carrying an operator's own policy keeps it", context do
    %{plan: plan, names: names, run: run} = requires_bao(context)
    role = "/v1/auth/#{names[:auth_path]}/role/troupe-plane-setup-#{run}"

    :ok =
      root(:post, role, %{
        "bound_service_account_names" => ["troupe-plane"],
        "bound_service_account_namespaces" => ["troupe-system"],
        "audience" => "troupe-kms",
        "token_ttl" => 3600,
        "token_policies" => ["operators-own", "troupe-plane-s#{run}"]
      })

    assert {:ok, first} = Setup.run(plan, as_root())
    assert {"role auth/#{names[:auth_path]}/role/troupe-plane-setup-#{run}", :wrote, nil} in first

    {:ok, %{"token_policies" => carried}} = get(role)
    assert "operators-own" in carried
    for grant <- Policy.plane_grants(), do: assert("#{grant.policy}-s#{run}" in carried)

    assert {:ok, second} = Setup.run(plan, as_root())

    assert {"role auth/#{names[:auth_path]}/role/troupe-plane-setup-#{run}", :unchanged, nil} in second

    assert {:ok, %{"token_policies" => ^carried}} = get(role)
  end

  test "a key already there is never touched, a pod's MCP identity key included", context do
    %{plan: plan, names: names} = requires_bao(context)
    transit = names[:transit_mount]
    :ok = root(:post, "/v1/sys/mounts/#{transit}", %{"type" => "transit"})
    :ok = root(:post, "/v1/#{transit}/keys/troupe-w-dev.jira", %{"type" => "rsa-2048"})
    # The plane's own key, made before by hand with another type.
    :ok = root(:post, "/v1/#{transit}/keys/troupe-plane-web-push", %{"type" => "ed25519"})
    {:ok, before} = get("/v1/#{transit}/keys/troupe-w-dev.jira")

    assert {:ok, results} = Setup.run(plan, as_root())
    assert {"engine #{transit} (transit)", :unchanged, nil} in results
    assert {"key #{transit}/keys/troupe-plane-web-push", :unchanged, nil} in results
    refute Enum.any?(results, fn {step, _, _} -> step =~ "troupe-w-" and step =~ "key" end)

    assert {:ok, ^before} = get("/v1/#{transit}/keys/troupe-w-dev.jira")
    assert {:ok, %{"type" => "ed25519"}} = get("/v1/#{transit}/keys/troupe-plane-web-push")
  end

  test "without a token it refuses in a sentence and changes nothing", context do
    %{plan: plan, names: names} = requires_bao(context)

    for token <- [nil, ""] do
      assert {:error, sentence} = Setup.run(plan, address: address(), token: token)
      assert sentence =~ "no setup token"
    end

    assert {:error, :not_found} = get("/v1/sys/mounts/#{names[:transit_mount]}")
  end

  test "a step that fails is said and the rest are still done", context do
    %{plan: plan, names: names, run: run} = requires_bao(context)
    :ok = root(:delete, "/v1/sys/auth/#{names[:auth_path]}", nil)

    assert {:error, results} = Setup.run(plan, as_root())

    assert {_, :failed, why} =
             List.keyfind(
               results,
               "role auth/#{names[:auth_path]}/role/troupe-plane-setup-#{run}",
               0
             )

    assert why =~ "no auth method at auth/#{names[:auth_path]}"
    assert {"policy troupe-plane-s#{run}", :wrote, nil} in results
    assert {"auth #{names[:people][:auth_path]} (jwt)", :wrote, nil} in results
  end

  test "the token Policy.setup_token/1 renders is enough for all of it", context do
    %{plan: plan, names: names, run: run} = requires_bao(context)

    [_, policy] =
      Regex.run(
        ~r/<<'POLICY'\n(.*)\nPOLICY\n/s,
        Policy.setup_token(Keyword.put(names, :people_auth_path, names[:people][:auth_path]))
      )

    token = token_of(policy, "setup-troupe-#{run}")

    assert {:ok, first} = Setup.run(plan, address: address(), token: token, say: fn _ -> :ok end)
    assert Enum.all?(first, &match?({_, :wrote, _}, &1)), inspect(first)

    assert {:ok, second} = Setup.run(plan, address: address(), token: token, say: fn _ -> :ok end)
    assert Enum.all?(second, &match?({_, :unchanged, nil}, &1)), inspect(second)
  end

  # -- helpers ------------------------------------------------------------------

  # A token carrying `policy`, written under `name` for the length of the test.
  defp token_of(policy, name) do
    :ok = root(:post, "/v1/sys/policies/acl/#{name}", %{"policy" => policy})
    on_exit(fn -> root(:delete, "/v1/sys/policies/acl/#{name}", nil) end)

    {:ok, %{"auth" => %{"client_token" => token}}} =
      post("/v1/auth/token/create", %{"policies" => [name], "ttl" => "10m"})

    token
  end

  # The plan's policy names, each with the run's number, wherever a role names them.
  defp rename(plan, run) do
    name = &"#{&1}-s#{run}"

    %{
      plan
      | policies: Enum.map(plan.policies, &%{&1 | name: name.(&1.name)}),
        roles: Enum.map(plan.roles, &%{&1 | policies: Enum.map(&1.policies, name)}),
        people: %{
          plan.people
          | policy: %{plan.people.policy | name: name.(plan.people.policy.name)},
            role: %{plan.people.role | policies: Enum.map(plan.people.role.policies, name)},
            invite_policy: %{plan.people.invite_policy | name: name.(plan.people.invite_policy.name)},
            invite_role: %{
              plan.people.invite_role
              | policies: Enum.map(plan.people.invite_role.policies, name)
            },
            slots:
              for slot <- plan.people.slots do
                %{
                  policy: %{slot.policy | name: name.(slot.policy.name)},
                  role: %{slot.role | policies: Enum.map(slot.role.policies, name)}
                }
              end
        }
    }
  end

  defp policy_names(plan) do
    [plan.people.policy.name, plan.people.invite_policy.name] ++
      Enum.map(plan.people.slots, & &1.policy.name) ++ Enum.map(plan.policies, & &1.name)
  end

  defp as_root(extra \\ []),
    do: Keyword.merge([address: address(), token: root_token(), say: fn _ -> :ok end], extra)

  defp requires_bao(%{plan: _} = context), do: context
  defp requires_bao(_), do: flunk("no OpenBao; see the message from setup_all")

  defp address,
    do: Application.get_env(:troupe_worker, :kms, [])[:address] || "http://localhost:28200"

  defp root_token, do: Application.get_env(:troupe_worker, :kms, [])[:token] || "troupe-dev-root"

  defp reachable? do
    match?(
      {:ok, %{status: 200}},
      Req.request(method: :get, url: address() <> "/v1/sys/health", retry: false)
    )
  rescue
    _ -> false
  end

  defp get(path) do
    case request(:get, path, nil) do
      {:ok, %{status: 200, body: %{"data" => data}}} -> {:ok, data}
      {:ok, %{status: status}} when status in [400, 404] -> {:error, :not_found}
      other -> {:error, other}
    end
  end

  defp post(path, body) do
    case request(:post, path, body) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      other -> {:error, other}
    end
  end

  defp root(method, path, body) do
    case request(method, path, body) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      other -> {:error, other}
    end
  end

  defp request(method, path, body) do
    Req.request(
      [
        method: method,
        url: address() <> path,
        headers: [{"x-vault-token", root_token()}],
        retry: false
      ] ++
        if(body, do: [json: body], else: [])
    )
  end
end
