defmodule Troupe.Plane.ReleaseTest do
  @moduledoc """
  The setup Job's entry point (#1483): what it writes for this plane, from the grants and
  the chart's environment, and that it writes nothing without the operator's token.
  `Troupe.KMS.SetupTest` proves the writing itself against the development OpenBao.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.KMS.Policy
  alias Troupe.Plane.Identity
  alias Troupe.Plane.Release

  test "without the setup token it refuses in a sentence and asks OpenBao nothing" do
    me = self()

    for env <- [%{}, %{"TROUPE_BAO_SETUP_TOKEN" => ""}, %{"TROUPE_BAO_SETUP_TOKEN" => "  "}] do
      # An address nothing answers at: a request would be an error, not a refusal.
      env = Map.put(env, "TROUPE_BAO_ADDR", "http://127.0.0.1:1")

      assert {:error, sentence} = Release.openbao_setup(env, say: &send(me, {:said, &1}))
      assert sentence =~ "TROUPE_BAO_SETUP_TOKEN is not set"
      assert sentence =~ "writes nothing"
    end

    refute_received {:said, _}
  end

  test "the plan writes a policy and a role for each profile a team is granted, with its teams" do
    run = System.unique_integer([:positive])
    team_with_grant("g-dev-#{run}", "coder-#{run}", name: "dev-#{run}")
    ux = team_with_grant("g-ux-#{run}", "coder-#{run}", name: "ux-#{run}")
    {:ok, _} = Identity.grant(ux, "writer-#{run}")

    me = self()

    # A token, but nothing at the address: every step fails, and each is said.
    env = %{"TROUPE_BAO_SETUP_TOKEN" => "t", "TROUPE_BAO_ADDR" => "http://127.0.0.1:1"}
    assert {:error, results} = Release.openbao_setup(env, say: &send(me, {:said, &1}))

    policies = for {"policy " <> name, :failed, _} <- results, do: name
    assert Policy.worker_policy_name("coder-#{run}") in policies
    assert Policy.worker_policy_name("writer-#{run}") in policies
    assert_received {:said, "openbao setup: engine transit (transit): failed" <> _}

    plan =
      Release.openbao_plan(
        %{"TROUPE_NAMESPACE_PREFIX" => "tw-", "TROUPE_BAO_ROLE" => "plane-role"},
        [{"coder-#{run}", ["dev-#{run}", "ux-#{run}"]}]
      )

    coder = Enum.find(plan.policies, &(&1.name == "troupe-worker-coder-#{run}"))
    assert coder.text == Policy.worker("secret", ["dev-#{run}", "ux-#{run}"])

    [plane, worker] = plan.roles
    assert plane.name == "plane-role"
    assert plane.policies == Enum.map(Policy.plane_grants(), & &1.policy)
    assert worker.fields["bound_service_account_namespaces"] == ["tw-coder-#{run}"]
    assert plan.people == nil
  end

  test "people's keys are set up where the chart asks, trusting this plane's own address" do
    plan =
      Release.openbao_plan(
        %{"TROUPE_BAO_PEOPLE" => "true", "TROUPE_BASE_URL" => "https://plane.example.test"},
        []
      )

    assert plan.people.auth_path == "jwt"
    # The issuer is the mount's to bind, where OpenBao keeps it; a role drops it.
    assert plan.people.issuer == "https://plane.example.test"
    refute Map.has_key?(plan.people.role.fields, "bound_issuer")
    assert plan.people.role.fields["bound_audiences"] == ["troupe-kms"]
  end
end
