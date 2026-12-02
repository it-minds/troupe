defmodule Troupe.Plane.GitopsPlaneTriggersTest do
  @moduledoc """
  A gitops plane whose deployment leaves the triggers to the plane (`gitops_triggers:
  plane`, #1316): a repository holds the profiles and the policy, and the triggers are rows
  the console, a team admin and a member write, as on a direct plane.

  What each test checks is what the plane then fires — its rows and the audit trail — and
  what it says of itself: `admin.provisioning.mode`, and the `Trigger` resources it lists
  for a copy. The cluster is `FakeCluster`, in memory.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{Admin, Audit, FakeCluster, Gitops, Identity, Triggers}
  alias Troupe.Plane.Admin.API
  alias Troupe.Plane.Gitops.Profiles

  @moduletag timeout: 60_000

  @flux "kustomize-controller"

  setup do
    Application.put_env(:troupe_plane, :platform_admin_group, "platform")
    Application.put_env(:troupe_plane, :provisioning_mode, :gitops)
    Application.put_env(:troupe_plane, :gitops_triggers, :plane)

    on_exit(fn ->
      for key <- ~w(platform_admin_group provisioning_mode gitops_triggers)a do
        Application.delete_env(:troupe_plane, key)
      end
    end)

    {:ok, group} = Identity.upsert_group(%{external_id: "platform", display_name: "platform"})
    {:ok, _} = Identity.enable_team(group, %{name: "platform"})
    FakeCluster.start()

    flux(profile("dev"))
    {:ok, _} = Gitops.sync(Profiles)

    team = team_with_grant("engineering", "dev", name: "engineering", budget_micros: 0)
    {:ok, principal, _secret} = principal!(team, %{name: "nightly", profiles: ["dev"]})

    %{
      root: Admin.actor_for(person("root@example.test", ["platform"])),
      team: team,
      principal: principal
    }
  end

  defp profile(name) do
    %{
      "apiVersion" => "troupe.dev/v1alpha1",
      "kind" => "WorkerProfile",
      "metadata" => %{"name" => name, "namespace" => FakeCluster.namespace()},
      "spec" => %{
        "image" => %{"repository" => "ghcr.io/troupe/worker", "tag" => "1.2.3"},
        "sessionsPerPod" => 4,
        "llm" => %{"endpoint" => "https://gateway.example.test/v1", "model" => "gpt-4o"}
      }
    }
  end

  defp manifest(name, spec \\ %{}) do
    %{
      "apiVersion" => "troupe.dev/v1alpha1",
      "kind" => "Trigger",
      "metadata" => %{"name" => name, "namespace" => FakeCluster.namespace()},
      "spec" =>
        Map.merge(
          %{
            "principal" => "svc:engineering/nightly",
            "profile" => "dev",
            "source" => %{"kind" => "schedule", "cron" => "0 3 * * 1-5"},
            "promptTemplate" => "Summarise what changed yesterday."
          },
          spec
        )
    }
  end

  defp flux(manifest) do
    {:ok, applied} = FakeCluster.apply_as(@flux, manifest)
    applied
  end

  defp put(actor, attrs) do
    API.call(
      "admin.trigger.put",
      %{
        "trigger" =>
          Map.merge(
            %{
              "team" => "engineering",
              "name" => "weekly",
              "principal" => "svc:engineering/nightly",
              "profile" => "dev",
              "source" => %{"kind" => "schedule", "cron" => "0 6 * * 1"},
              "prompt_template" => "What moved this week?"
            },
            attrs
          )
      },
      actor
    )
  end

  describe "a pass" do
    test "reads the profiles and makes no trigger of a Trigger resource", context do
      flux(manifest("engineering.nightly-digest"))

      outcomes = Gitops.sync_all()
      assert %{"WorkerProfile" => {:ok, _}} = outcomes
      refute Map.has_key?(outcomes, "Trigger")
      assert Triggers.get(context.team, "nightly-digest") == nil
      assert Gitops.reports("Trigger") == []
    end

    test "leaves a row nobody copied alone, and reports nothing missing", context do
      assert {:ok, _} = put(context.root, %{})
      Gitops.sync_all()

      assert Triggers.get(context.team, "weekly")
      assert Gitops.reports("Trigger") == []
    end
  end

  describe "writes work as on a direct plane" do
    test "admin.trigger.put makes, switches and changes a trigger, and delete removes it",
         context do
      assert {:ok, %{trigger: %{"name" => "weekly"}}} = put(context.root, %{})
      assert {:ok, _} = put(context.root, %{"enabled" => false})
      refute Triggers.get(context.team, "weekly").enabled

      assert {:ok, %{deleted: true}} =
               API.call(
                 "admin.trigger.delete",
                 %{"team" => "engineering", "name" => "weekly"},
                 context.root
               )

      assert Triggers.get(context.team, "weekly") == nil
      refute Enum.any?(Audit.list(actor: "root@example.test"), &(&1.detail["outcome"] == "refused"))
    end

    test "the namespace's Trigger resources are listed, and Copy makes a copied row", context do
      flux(manifest("engineering.nightly-digest"))

      assert {:ok, %{listed: true, resources: [listed]}} =
               Admin.triggers_repository(context.root, "engineering")

      assert %{"resource" => "engineering.nightly-digest", "passes" => true, "copy" => nil} =
               listed

      assert {:ok, %{made: true}} = Admin.trigger_copy(context.root, "engineering.nightly-digest")
      trigger = Triggers.get(context.team, "nightly-digest")
      assert trigger.copied_from == "engineering.nightly-digest"
      assert trigger.copied_generation == 1
      assert trigger.resource_generation == nil

      # A pass does not take it over: the plane holds it.
      Gitops.sync_all()
      assert Triggers.get(context.team, "nightly-digest").copied_from == "engineering.nightly-digest"
      assert Triggers.get(context.team, "nightly-digest").resource_generation == nil
    end
  end

  describe "switching a running plane from repository to plane" do
    test "keeps each row the repository made, as a copy of its resource, audited once",
         context do
      Application.put_env(:troupe_plane, :gitops_triggers, :repository)
      flux(manifest("engineering.nightly-digest"))
      Gitops.sync_all()
      before = Triggers.get(context.team, "nightly-digest")
      assert before.resource_generation == 1

      Application.put_env(:troupe_plane, :gitops_triggers, :plane)
      Gitops.sync_all()
      Gitops.sync_all()

      after_ = Triggers.get(context.team, "nightly-digest")
      assert after_.id == before.id
      assert after_.resource_generation == nil
      assert after_.copied_from == "engineering.nightly-digest"
      assert after_.copied_generation == 1
      assert length(Triggers.revisions(after_)) == 1

      assert [event] =
               Audit.list(actor: "system:gitops", kind: "trigger")
               |> Enum.filter(&(&1.action == "trigger.copy"))

      assert event.subject_id == "engineering/nightly-digest"

      assert event.detail == %{
               "__resource__" => "engineering.nightly-digest",
               "__generation__" => 1,
               "via" => "gitops_triggers"
             }

      # Drift shows as it does for a copy, and the resource's going leaves it running.
      flux(manifest("engineering.nightly-digest", %{"promptTemplate" => "Last week, please."}))
      {:ok, %{resources: [listed]}} = Admin.triggers_repository(context.root, "engineering")
      assert %{"state" => "changed"} = listed["copy"]

      FakeCluster.delete("Trigger", "engineering.nightly-digest")
      Gitops.sync_all()
      assert Triggers.get(context.team, "nightly-digest")
    end
  end

  describe "what the plane says of itself" do
    test "admin.provisioning.mode says which way the triggers go", context do
      assert {:ok, %{mode: :gitops, triggers: :plane}} = Admin.provisioning_mode(context.root)

      Application.put_env(:troupe_plane, :gitops_triggers, :repository)
      assert {:ok, %{mode: :gitops, triggers: :repository}} = Admin.provisioning_mode(context.root)

      Application.put_env(:troupe_plane, :provisioning_mode, :direct)
      assert {:ok, %{mode: :direct, triggers: :plane}} = Admin.provisioning_mode(context.root)
    end

    test "the chart's gitops Role reads the Trigger resources, and watches them only to follow" do
      rbac =
        "../../../../../charts/troupe/templates/plane-rbac.yaml"
        |> Path.expand(__DIR__)
        |> File.read!()

      [gitops | _] =
        rbac
        |> String.split("{{- if eq .Values.plane.provisioningMode \"gitops\" }}")
        |> List.last()
        |> String.split("{{- else }}")

      assert gitops =~
               ~s(resources: ["triggers"]\n    {{- if eq .Values.plane.gitops.triggers "plane" }}\n) <>
                 ~s(    verbs: ["get", "list"]\n    {{- end }}\n)

      assert gitops =~
               ~s({{- if ne .Values.plane.gitops.triggers "plane" }}\n) <>
                 ~s(    verbs: ["get", "list", "watch"]\n)
    end
  end
end
