defmodule Troupe.KMS.PolicyTest do
  @moduledoc """
  What the plane's OpenBao role must be granted, written down once (#765).

  The plane checks `Policy.plane_grants/1` against its own token and prints the lines for
  a grant it lacks; `docs/admin/openbao.md` is written from the same list. These prove
  the page is current, that every rule can be asked about at a concrete path, and that the
  policy texts the tests elsewhere install against a real OpenBao did not change when they
  came to be rendered from rules.
  """

  use ExUnit.Case, async: true

  alias Mix.Tasks.Troupe.Openbao.Policy, as: Task
  alias Troupe.KMS.Policy

  @root Path.expand("../../../../..", __DIR__)

  test "docs/admin/openbao.md is what mix troupe.openbao.policy writes" do
    assert File.read!(Path.join(@root, Task.output())) == Task.render(),
           "docs/admin/openbao.md is stale: run `mix troupe.openbao.policy` and commit it"
  end

  # The kind cluster's plane logs in under a role made from this file, so the cluster suite
  # checks the grants against what the page asks for and nothing more.
  test "dev/kind/openbao-plane.yaml is what mix troupe.openbao.policy writes" do
    assert File.read!(Path.join(@root, Task.kind_output())) == Task.render_kind(),
           "dev/kind/openbao-plane.yaml is stale: run `mix troupe.openbao.policy` and commit it"

    kind = Task.render_kind()
    [_line, carried] = Regex.run(~r/token_policies=(\S+)/, kind)
    policies = Enum.map(Policy.plane_grants(), & &1.policy)

    assert String.split(carried, ",") == policies
    for policy <- policies, do: assert(kind =~ "  #{policy}.hcl: |\n")
  end

  # `token_policies` replaces the role's list, so a section's line that left out a policy an
  # earlier line gave undid that section (#971: the GitHub App's dropped the invitations').
  test "no role line on the page takes away a policy another gave, and the last names all" do
    lines =
      Regex.scan(~r{^bao write auth/kubernetes/role/troupe-plane .*token_policies=(\S+)}m, Task.render())
      |> Enum.map(fn [_line, carried] -> String.split(carried, ",") end)

    every = Enum.map(Policy.plane_grants(), & &1.policy)

    assert length(lines) > length(Policy.plane_grants())
    assert Enum.sort(List.last(lines)) == Enum.sort(every)

    lines
    |> Enum.drop(1)
    |> Enum.reduce(hd(lines), fn carried, before ->
      assert before -- carried == [], "a later role line drops #{inspect(before -- carried)}"
      carried
    end)

    for section_line <- Enum.drop(lines, 1), do: assert(Enum.sort(section_line) == Enum.sort(every))
  end

  test "every grant the plane checks is on the page, with its policy and every path" do
    page = Task.render()

    for grant <- Policy.plane_grants() do
      assert page =~ "`#{grant.policy}`"

      for {path, _capabilities} <- grant.rules do
        assert page =~ ~s(path "#{path}"), "#{grant.id}: #{path} is not on the page"
      end
    end
  end

  test "each grant's policy is the one the code renders for that use" do
    by_id = Map.new(Policy.plane_grants(), &{&1.id, Policy.grant_policy(&1)})

    assert by_id["session-tokens"] == Policy.signing()
    assert by_id["plane-signing"] == Policy.plane_signing()
    assert by_id["erasure"] == Policy.plane()
    assert by_id["github-app"] == Policy.github_app()
    assert by_id["trigger-signatures"] == Policy.trigger_signatures()
  end

  test "a rule's pattern becomes a path OpenBao can be asked about" do
    assert Policy.probe_path("secret/metadata/troupe/teams/+/sessions/*") ==
             "secret/metadata/troupe/teams/troupe-check/sessions/troupe-check"

    assert Policy.probe_path("transit/sign/troupe-plane-signing") ==
             "transit/sign/troupe-plane-signing"

    assert Policy.probe_path("transit/sign/troupe-w-dev.*") ==
             "transit/sign/troupe-w-dev.troupe-check"
  end

  test "the deployment's names reach every rule" do
    grants =
      Policy.plane_grants(
        kv_mount: "kv",
        transit_mount: "keys",
        session_key: "tokens",
        signing_key: "word",
        github_key: "app",
        github_webhook_key: "hook"
      )

    paths = for grant <- grants, {path, _} <- grant.rules, do: path
    assert Enum.all?(paths, &(String.starts_with?(&1, "kv/") or String.starts_with?(&1, "keys/")))
    assert "keys/sign/tokens" in paths
    assert "keys/sign/word" in paths
    assert "keys/sign/app" in paths
    assert "keys/hmac/hook/sha2-256" in paths
  end

  describe "the lines that grant one" do
    setup do
      %{grant: Enum.find(Policy.plane_grants(), &(&1.id == "plane-signing"))}
    end

    test "write the policy and add it to the role, keeping what the token carries", %{
      grant: grant
    } do
      lines =
        Policy.grant_lines(grant, role: "troupe-plane", policies: ["default", "troupe-plane"])

      assert lines =~ "bao policy write troupe-plane-signing - <<'POLICY'\n"
      assert lines =~ ~s(path "transit/keys/troupe-plane-signing/rotate")
      assert lines =~ "\nPOLICY\n"

      assert lines =~
               "bao write auth/kubernetes/role/troupe-plane token_policies=troupe-plane,troupe-plane-signing\n"
    end

    test "name a new static token where the plane has one", %{grant: grant} do
      lines = Policy.grant_lines(grant, role: nil, policies: ["default", "troupe-plane"])
      assert lines =~ "bao token create -policy=troupe-plane -policy=troupe-plane-signing"
    end
  end

  test "the plane's role line carries every required grant's policy and no other" do
    line = Policy.plane_role_line(namespace: "troupe", auth_path: "k8s")

    assert line =~ "bao write auth/k8s/role/troupe-plane "
    assert line =~ "bound_service_account_namespaces=troupe "
    assert line =~ "audience=troupe-kms "
    assert line =~ "token_policies=troupe-plane-session-tokens,troupe-plane-signing,troupe-plane "
    refute line =~ "troupe-plane-github"
  end

  describe "the setup Job's token" do
    test "is on the page as Policy.setup_token/1 renders it, with the Secret it goes in" do
      page = Task.render()

      assert page =~ String.trim_trailing(Policy.setup_token())
      assert page =~ "kubectl -n troupe-system create secret generic troupe-openbao-setup --from-file=token=setup-token"
      assert page =~ "### Without the Job"
    end

    test "may write Troupe's policies and roles and nothing that deletes, reads a secret or widens itself" do
      lines = Policy.setup_token()

      assert lines =~ "bao policy write setup-troupe - <<'POLICY'\n"
      assert lines =~ ~s(path "sys/policies/acl/troupe-*")
      assert lines =~ ~s(path "auth/kubernetes/role/troupe-*")
      assert lines =~ ~s(path "transit/keys/troupe-session-tokens")
      assert lines =~ "bao token create -policy=setup-troupe -ttl=24h -field=token > setup-token"

      refute lines =~ "delete"
      refute lines =~ ~s(path "secret/)
      refute lines =~ "transit/sign"
      refute lines =~ "troupe-w-"
      refute String.starts_with?(Policy.setup_policy_name(), "troupe-")
    end

    test "names the deployment's mounts and auth paths" do
      lines = Policy.setup_token(kv_mount: "kv", transit_mount: "keys", auth_path: "k8s", people_auth_path: "people")

      assert lines =~ ~s(path "sys/mounts/kv")
      assert lines =~ ~s(path "keys/keys/troupe-plane-signing")
      assert lines =~ ~s(path "auth/k8s/role/troupe-*")
      assert lines =~ ~s(path "sys/auth/people")
      assert lines =~ ~s(path "auth/people/config")
    end
  end

  test "the roles setup writes are the ones the docs' lines make" do
    line = Policy.plane_role_line(namespace: "troupe")
    role = Policy.plane_role(namespace: "troupe")

    assert line =~ "bound_service_account_names=#{hd(role["bound_service_account_names"])} "
    assert line =~ "bound_service_account_namespaces=troupe "
    assert line =~ "audience=#{role["audience"]} "
    assert role["token_ttl"] == 3600 and line =~ "ttl=1h"

    assert Policy.worker_role("dev", namespace_prefix: "tw-")["bound_service_account_namespaces"] == ["tw-dev"]
    assert Policy.worker_role("dev")["bound_service_account_names"] == ["troupe-worker"]
  end

  test "a person's policy names their own subtree and nobody else's" do
    policy = Policy.person_for("secret", "ada")

    refute policy =~ "invited"
    refute policy =~ "+"
  end

  test "the invite policy is create, in one invitee's area for one session" do
    assert Policy.invite_for("secret", "bea", "s-1") == """
           path "secret/data/troupe/people/bea/invited/s-1/*" {
             capabilities = ["create"]
           }
           """

    template = Policy.invite("secret", "auth_jwt_1234")

    assert template =~ "people/{{identity.entity.aliases.auth_jwt_1234.metadata.invitee}}/invited/"
    assert template =~ "/invited/{{identity.entity.aliases.auth_jwt_1234.metadata.session}}/*"
  end

  test "the lease policy reads one slot" do
    assert Policy.lease_for("secret", "bea", "mail") == ~s"""
           path "secret/data/troupe/people/bea/mcp/mail" {
             capabilities = ["read"]
           }
           """

    template = Policy.lease("secret", "auth_jwt_1234")
    assert template =~ "people/{{identity.entity.aliases.auth_jwt_1234.metadata.name}}/mcp/"
    assert template =~ "/mcp/{{identity.entity.aliases.auth_jwt_1234.metadata.slot}}\""
  end

  test "the connect policy deletes one slot and reads nothing" do
    assert Policy.connect_for("secret", "bea", "mail") == ~s"""
           path "secret/metadata/troupe/people/bea/mcp/mail" {
             capabilities = ["delete"]
           }
           """
  end

  test "the setup Job's token may write both of people's roles" do
    assert Policy.setup_token() =~ ~s(path "auth/jwt/role/troupe-*")
  end

  test "the page carries the lines for people's policies" do
    lines = Policy.people_lines()

    assert Task.render() =~ String.trim_trailing(lines)

    {invite, _} = :binary.match(lines, "bao policy write troupe-invite ")
    {person, _} = :binary.match(lines, "bao policy write troupe-person ")
    assert invite < person
  end

  # The texts other suites install into a real OpenBao, as they were written by hand
  # before they were rendered from rules: a byte changed would be a policy changed.
  test "the plane's erasure policy is the text it always was" do
    assert Policy.plane("secret") == """
           path "secret/metadata/troupe/teams/+/sessions/*" {
             capabilities = ["delete", "list", "read"]
           }

           path "secret/metadata/troupe/people/+/sessions/*" {
             capabilities = ["delete", "list", "read"]
           }

           path "secret/metadata/troupe/people/+/mcp/*" {
             capabilities = ["list", "read"]
           }
           """

    assert Policy.signing() == """
           path "transit/sign/troupe-session-tokens" {
             capabilities = ["create", "update"]
           }

           path "transit/keys/troupe-session-tokens" {
             capabilities = ["read"]
           }
           """
  end
end
