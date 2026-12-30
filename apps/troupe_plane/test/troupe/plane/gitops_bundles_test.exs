defmodule Troupe.Plane.GitopsBundlesTest do
  @moduledoc """
  A channel's configuration bundle in GitOps mode (#1198): a repository holds it as a
  `ConfigBundle` resource, something else applies it, and the plane's pass publishes it as
  the channel's next version when its content changes, as `system:gitops`.
  """

  use Troupe.Plane.DataCase, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Troupe.Plane.{Admin, Audit, Bundles, FakeCluster, Fleet, Gitops, Identity, Repo}
  alias Troupe.Plane.Admin.API
  alias Troupe.Plane.Fleet.Bundle
  alias Troupe.Plane.Fleet.Extends
  alias Troupe.Plane.Gitops.Bundles, as: GitopsBundles
  alias Troupe.Plane.Gitops.{Profiles, Triggers}
  alias Troupe.Plane.Settings
  alias Troupe.Protocol.Bundle, as: Document

  @moduletag timeout: 60_000

  @flux "kustomize-controller"
  @source "https://git.example.com/fleet.git, bundles/"

  setup do
    Application.put_env(:troupe_plane, :platform_admin_group, "platform")
    Application.put_env(:troupe_plane, :provisioning_mode, :gitops)
    Application.put_env(:troupe_plane, :gitops_source, @source)

    on_exit(fn ->
      for key <- ~w(platform_admin_group provisioning_mode gitops_source)a do
        Application.delete_env(:troupe_plane, key)
      end
    end)

    {:ok, group} = Identity.upsert_group(%{external_id: "platform", display_name: "platform"})
    {:ok, _} = Identity.enable_team(group, %{name: "platform"})
    FakeCluster.start()

    %{root: Admin.actor_for(person("root@example.test", ["platform"]))}
  end

  defp document(prompt \\ "You review pull requests.") do
    %{
      "schema" => 1,
      "agents" => [
        %{"name" => "pr-reviewer", "definition" => "---\nmode: primary\n---\n#{prompt}"}
      ],
      "skills" => [
        %{
          "name" => "checklist",
          "description" => "How we review.",
          "files" => %{"SKILL.md" => "---\nname: checklist\n---\nRead the diff first."}
        }
      ]
    }
  end

  defp manifest(channel, spec, annotations \\ nil) do
    metadata = %{"name" => channel, "namespace" => FakeCluster.namespace()}

    %{
      "apiVersion" => "troupe.dev/v1alpha1",
      "kind" => "ConfigBundle",
      "metadata" =>
        if(annotations, do: Map.put(metadata, "annotations", annotations), else: metadata),
      "spec" => spec
    }
  end

  defp flux(manifest) do
    {:ok, applied} = FakeCluster.apply_as(@flux, manifest)
    applied
  end

  defp pass do
    {:ok, outcomes} = Gitops.sync(GitopsBundles)
    Map.new(outcomes, &{&1.name, &1})
  end

  defp versions(channel), do: channel |> Bundles.list() |> Enum.map(& &1.version)

  # What the plane recorded of the bundles it read, newest first.
  defp trail, do: Audit.list(actor: "system:gitops", kind: "bundle")

  defp profile(name, spec) do
    %{
      "apiVersion" => "troupe.dev/v1alpha1",
      "kind" => "WorkerProfile",
      "metadata" => %{"name" => name, "namespace" => FakeCluster.namespace()},
      "spec" =>
        Map.merge(
          %{
            "image" => %{"repository" => "ghcr.io/troupe/worker", "tag" => "1.2.3"},
            "sessionsPerPod" => 4,
            "llm" => %{"endpoint" => "https://gateway.example.test/v1", "model" => "gpt-4o"}
          },
          spec
        )
    }
  end

  describe "a channel follows its ConfigBundle" do
    test "a new resource is the channel's first version, by system:gitops, with its generation" do
      flux(manifest("stable", document(), %{"troupe.dev/revision" => "4f2a9c1"}))

      assert %{"stable" => %{state: :created, problem: nil, generation: 1}} = pass()

      assert [%Bundle{} = v1] = Bundles.list("stable")
      assert v1.version == 1
      assert v1.published_by == "system:gitops"
      assert v1.resource_generation == 1
      assert v1.source_revision == "4f2a9c1"
      # The file's hash is the version's: the spec is published as it is.
      assert v1.hash == Document.hash(document())
      assert v1.content == document()

      hold = Bundles.hold("stable")
      assert {hold.version, hold.hash, hold.resource_generation} == {1, v1.hash, 1}

      assert [event] = trail()
      assert event.action == "bundle.publish"
      assert event.subject_id == "stable"

      assert %{
               "version" => 1,
               "hash" => hash,
               "resource" => "stable",
               "generation" => 1,
               "revision" => "4f2a9c1"
             } = event.detail

      assert hash == v1.hash
    end

    test "a ConfigBundle's base instruction reaches the published document" do
      flux(manifest("stable", Map.put(document(), "instructions", %{"base" => "Ours."})))
      assert %{"stable" => %{state: :created, problem: nil}} = pass()

      assert Bundles.current("stable").content["instructions"] == %{"base" => "Ours."}
      assert Bundles.base_instructions("stable") == "Ours."
    end

    test "two passes over one resource publish once" do
      flux(manifest("stable", document()))

      assert %{"stable" => %{state: :created}} = pass()
      assert %{"stable" => %{state: :unchanged}} = pass()
      assert %{"stable" => %{state: :unchanged}} = pass()

      assert versions("stable") == [1]
      assert length(trail()) == 1
    end

    test "a changed spec is the next version, and a revert is one more, never the old number" do
      flux(manifest("stable", document()))
      pass()

      flux(manifest("stable", document("You review, and you are brief.")))
      assert %{"stable" => %{state: :changed, generation: 2}} = pass()
      assert versions("stable") == [2, 1]
      assert Bundles.current("stable").resource_generation == 2

      flux(manifest("stable", document()))
      assert %{"stable" => %{state: :changed, generation: 3}} = pass()

      assert versions("stable") == [3, 2, 1]
      assert Bundles.current("stable").content == document()
      assert Bundles.hold("stable").version == 3
    end

    test "the first resource for a channel whose current version is its content adopts it" do
      {:ok, v1} = Bundles.publish("stable", document(), by: "root@example.test", announce: false)

      flux(manifest("stable", document()))
      assert %{"stable" => %{state: :created, problem: nil}} = pass()

      assert versions("stable") == [1]
      assert Bundles.hold("stable").version == 1
      assert Bundles.hold("stable").hash == v1.hash

      assert [event] = trail()
      assert event.action == "bundle.hold"
      assert event.detail["version"] == 1

      # A different content on a channel published by hand is its next version.
      flux(manifest("beta", document("Another.")))
      {:ok, _} = Bundles.publish("beta", document(), by: "root@example.test", announce: false)
      pass()
      assert versions("beta") == [2, 1]
      assert Bundles.get("beta", 2).published_by == "system:gitops"
    end

    test "a resource the repository removes releases the channel and retires nothing" do
      flux(manifest("stable", document()))
      pass()
      flux(manifest("stable", document("Second.")))
      pass()

      FakeCluster.delete("ConfigBundle", "stable")

      log = capture_log(fn -> assert %{"stable" => %{state: :removed}} = pass() end)
      assert log =~ "ConfigBundle stable is gone from the cluster"

      assert Bundles.hold("stable") == nil

      assert Enum.map(Bundles.list("stable"), &{&1.version, &1.retired_at}) == [
               {2, nil},
               {1, nil}
             ]

      assert Bundles.current("stable").version == 2

      # A session pinned to the first version still has what it had.
      assert %{bundle_version: 1, agents: agents} = Bundles.offering_at("stable", 1)
      assert "pr-reviewer" in agents

      assert [released | _] = trail()
      assert released.action == "bundle.release"

      assert released.detail == %{
               "resource" => "stable",
               "last_generation" => 2,
               "version" => 2,
               "hash" => Bundles.get("stable", 2).hash
             }

      # Nothing is said of it again.
      assert pass() == %{}
    end

    test "a version an administrator retires is reported, and not published again" do
      flux(manifest("stable", document()))
      pass()
      flux(manifest("stable", document("Second.")))
      pass()

      {:ok, _} = Bundles.retire("stable", 2, by: "root@example.test")

      for _pass <- 1..2 do
        assert %{"stable" => %{state: :unchanged, problem: "retired", reasons: [reason]}} = pass()
        assert reason =~ "v2, the repository's content, is retired: new sessions get v1"
      end

      assert versions("stable") == [2, 1]
      assert Bundles.current("stable").version == 1
      assert Gitops.report("ConfigBundle", "stable").problem == "retired"

      # A commit is what publishes again.
      flux(manifest("stable", document("Third.")))
      assert %{"stable" => %{state: :changed, problem: nil}} = pass()
      assert versions("stable") == [3, 2, 1]
      assert Gitops.report("ConfigBundle", "stable") == nil
    end
  end

  describe "a resource the plane cannot use" do
    test "publishes nothing, keeps the current version and is said once" do
      flux(manifest("stable", document()))
      pass()

      broken = Map.put(document(), "agents", [%{"name" => "Bad Name", "definition" => "x"}])
      flux(manifest("stable", broken))

      log =
        capture_log(fn ->
          assert %{"stable" => %{state: :refused, problem: "refused", reasons: [_ | _]}} = pass()
          assert %{"stable" => %{state: :refused}} = pass()
        end)

      assert length(String.split(log, "ConfigBundle stable at generation 2 is not used")) == 2

      assert versions("stable") == [1]
      assert Bundles.hold("stable").version == 1
      assert Gitops.report("ConfigBundle", "stable").generation == 2

      # Fixed, it is read again and published.
      flux(manifest("stable", document("Fixed.")))
      assert %{"stable" => %{state: :changed, problem: nil}} = pass()
      assert versions("stable") == [2, 1]
    end

    test "a new one that fails gets no hold" do
      flux(manifest("stable", Map.put(document(), "agentz", [])))

      assert %{"stable" => %{state: :refused, reasons: reasons}} = pass()
      assert Enum.any?(reasons, &(&1 =~ "agentz"))
      assert Bundles.hold("stable") == nil
      assert versions("stable") == []
    end

    test "over 1 MiB is refused, naming the limit" do
      big = document(String.duplicate("Review carefully. ", 70_000))
      flux(manifest("stable", big))

      assert %{"stable" => %{state: :refused, reasons: [reason]}} = pass()
      assert reason =~ "the limit is 1 MiB"
      assert reason =~ "#{byte_size(Jason.encode!(big))} bytes"
      assert versions("stable") == []
    end

    test "a channel the plane composes for a profile, or a document of no schema, is refused" do
      FakeCluster.put(manifest("profile:data-team", document()))
      flux(manifest("legacy", Map.delete(document(), "schema")))

      outcomes = pass()

      assert %{state: :refused, reasons: [composed]} = outcomes["profile:data-team"]
      assert composed =~ "is the bundle the plane composes for a profile"

      assert %{state: :refused, reasons: [schema]} = outcomes["legacy"]
      assert schema =~ "schema 1"

      assert versions("profile:data-team") == []
      assert versions("legacy") == []
    end
  end

  describe "the pass" do
    test "reads the bundles before the profiles, so a profile and its servers land in one pass" do
      assert hd(Gitops.sources()) == GitopsBundles

      server = %{"name" => "wiki", "url" => "https://wiki.example.test/mcp"}
      flux(manifest("stable", Map.put(document(), "mcp_servers", [server])))
      flux(profile("dev", %{"configBundleChannel" => "stable"}))

      assert %{"ConfigBundle" => {:ok, [_]}, "WorkerProfile" => {:ok, _}} = Gitops.sync_all()

      assert Bundles.current("stable").version == 1

      assert [%{"name" => "wiki"}] =
               get_in(FakeCluster.get("WorkerProfile", "dev"), ["spec", "mcpServers"])
    end

    test "a repository's profile that extends nothing has written no servers of its own" do
      server = %{"name" => "wiki", "url" => "https://wiki.example.test/mcp"}
      flux(manifest("stable", Map.put(document(), "mcp_servers", [server])))
      flux(profile("dev", %{"configBundleChannel" => "stable"}))
      Gitops.sync_all()

      assert Fleet.get_profile("dev").own_servers == []

      # A server its channel drops goes with it, never kept as the profile's own.
      flux(manifest("stable", document()))
      Gitops.sync_all()

      assert Extends.own_servers(Fleet.get_profile("dev")) == []
      assert get_in(FakeCluster.get("WorkerProfile", "dev"), ["spec", "mcpServers"]) in [nil, []]
    end

    test "a profile the organisation's channel lies under stays on its composed one, pass after pass" do
      flux(manifest("stable", document()))
      flux(manifest("org", document("legal")))
      flux(profile("dev", %{"configBundleChannel" => "stable"}))
      Gitops.sync_all()

      {:ok, _} = Settings.put("organisation_channel", "org", "test")

      for _pass <- 1..2 do
        Gitops.sync_all()

        row = Fleet.get_profile("dev")
        assert row.config_bundle_channel == "profile:dev"
        assert Bundles.current("profile:dev")
        assert row.spec["configBundleChannel"] == "stable"
      end
    end

    test "a cluster without the CRD reads every other kind, and the holds stay" do
      flux(manifest("stable", document()))
      pass()

      FakeCluster.unserve("ConfigBundle")
      flux(profile("dev", %{}))

      outcomes = Gitops.sync_all()
      assert {:error, %K8s.Discovery.Error{} = reason} = outcomes["ConfigBundle"]
      assert {:ok, [%{state: :created}]} = outcomes["WorkerProfile"]
      assert {:ok, _} = outcomes[Triggers.kind()]

      assert Gitops.unread("ConfigBundle", reason) =~ "apply this release's CRDs"
      assert Bundles.hold("stable")
      assert Fleet.get_profile("dev")
    end

    test "a child profile composed from a held channel is composed again when it changes" do
      Application.put_env(:troupe_plane, :egress_allowed, fn _host -> true end)
      on_exit(fn -> Application.delete_env(:troupe_plane, :egress_allowed) end)

      flux(manifest("standard-channel", document()))
      flux(profile("standard", %{"configBundleChannel" => "standard-channel"}))

      flux(%{
        "apiVersion" => "troupe.dev/v1alpha1",
        "kind" => "WorkerProfile",
        "metadata" => %{"name" => "data-team", "namespace" => FakeCluster.namespace()},
        "spec" => %{"extends" => "standard", "configBundleChannel" => "data"}
      })

      flux(manifest("data", %{"schema" => 1, "agents" => [agent("analyst")]}))
      Gitops.sync_all()

      composed = Fleet.get_profile("data-team").config_bundle_channel
      assert Bundles.Effective.reserved?(composed)
      before = Bundles.current(composed)
      assert before, "data-team has no bundle in effect"

      flux(manifest("standard-channel", Map.put(document(), "agents", [agent("lead")])))
      assert %{"standard-channel" => %{state: :changed}} = pass()

      after_change = Bundles.current(composed)
      assert after_change.version > before.version
      names = Enum.map(after_change.content["agents"], & &1["name"])
      assert "lead" in names and "analyst" in names
    end
  end

  describe "a person's publish and the pass on one channel" do
    test "one is first and the other after it, and nothing is corrupt" do
      flux(manifest("stable", document("From the repository.")))
      parent = self()

      by_hand =
        Task.async(fn ->
          Sandbox.allow(Repo, parent, self())

          Bundles.publish("stable", document("By hand."),
            by: "root@example.test",
            unheld: true,
            announce: false
          )
        end)

      pass()
      published = Task.await(by_hand)

      hold = Bundles.hold("stable")
      rows = Bundles.list("stable")

      # Consecutive numbers, and the hold names the repository's version.
      assert Enum.map(rows, & &1.version) == Enum.to_list(length(rows)..1//-1)

      assert Bundles.get("stable", hold.version).hash ==
               Document.hash(document("From the repository."))

      case published do
        # Before the pass: the pass published after it, and holds the channel now.
        {:ok, %Bundle{version: 1}} -> assert hold.version == 2
        # After it: refused, and only the repository's version is there.
        {:error, {:held, _hold}} -> assert Enum.map(rows, & &1.version) == [1]
      end
    end
  end

  describe "a person's publish on a channel a repository holds" do
    setup do
      flux(manifest("stable", document()))
      pass()
      :ok
    end

    test "is refused as managed_by_gitops, and the attempt is in the trail", context do
      params = %{"channel" => "stable", "content" => document("By hand.")}
      assert {:error, error} = API.call("admin.bundle.publish", params, context.root)

      assert error.message == "managed_by_gitops"
      assert error.code == -32_015
      assert error.data.kind == "ConfigBundle"
      assert error.data.name == "stable"
      assert error.data.source == @source

      assert error.data.reason =~
               "the channel stable is a ConfigBundle a repository holds (#{@source})"

      assert error.data.reason =~ "revert the commit"

      assert versions("stable") == [1]

      assert [event | _] = Audit.list(actor: "root@example.test")
      assert event.action == "bundle.publish"
      assert event.subject_id == "stable"
      assert event.detail == %{"outcome" => "refused", "reason" => "managed_by_gitops"}
    end

    test "on a channel no resource holds publishes as it always has", context do
      params = %{"channel" => "beta", "content" => document("By hand.")}

      assert {:ok, %{version: 1, published_by: "root@example.test"}} =
               API.call("admin.bundle.publish", params, context.root)

      assert Bundles.hold("beta") == nil
    end

    test "retiring, validating and previewing stay open", context do
      content = document("Another.")

      assert {:ok, %{ok: true, hash: hash}} =
               API.call("admin.bundle.validate", %{"content" => content}, context.root)

      assert hash == Document.hash(content)

      assert {:ok, _preview} =
               API.call(
                 "admin.bundle.preview",
                 %{"channel" => "stable", "content" => content},
                 context.root
               )

      assert {:ok, %{retired_at: %DateTime{}}} =
               API.call(
                 "admin.bundle.retire",
                 %{"channel" => "stable", "version" => 1},
                 context.root
               )
    end

    test "admin.bundle.channels lists the held, the unheld and the refused with no hold",
         context do
      flux(manifest("broken", Map.put(document(), "agentz", [])))
      flux(manifest("stable", document(), %{"troupe.dev/revision" => "4f2a9c1"}))
      pass()
      flux(profile("dev", %{"configBundleChannel" => "beta"}))
      {:ok, _} = Gitops.sync(Profiles)
      {:ok, _} = Bundles.publish("beta", document("By hand."), by: "root@example.test")

      assert {:ok, listed} = API.call("admin.bundle.channels", %{}, context.root)
      by = Map.new(listed, &{&1.channel, &1})

      assert Enum.map(listed, & &1.channel) == ["stable", "beta", "broken"]

      assert %{
               current: %{version: 1, published_by: "system:gitops"},
               followers: [],
               gitops: %{
                 locked: true,
                 source: @source,
                 resource: "stable",
                 generation: 1,
                 version: 1,
                 revision: "4f2a9c1",
                 problem: nil,
                 reasons: []
               }
             } = by["stable"]

      assert %{current: %{version: 1}, followers: ["dev"], gitops: nil} = by["beta"]

      assert %{current: nil, gitops: %{locked: false, problem: "refused", reasons: [_ | _]}} =
               by["broken"]

      # A direct plane reads no resource, so nothing it lists says gitops.
      Application.put_env(:troupe_plane, :provisioning_mode, :direct)
      assert {:ok, direct} = API.call("admin.bundle.channels", %{}, context.root)
      assert Enum.all?(direct, &is_nil(&1.gitops))
      refute Enum.any?(direct, &(&1.channel == "broken"))
    end

    test "a direct plane publishes a channel a hold was left on, and the hold goes", context do
      Application.put_env(:troupe_plane, :provisioning_mode, :direct)

      params = %{"channel" => "stable", "content" => document("By hand.")}
      assert {:ok, %{version: 2}} = API.call("admin.bundle.publish", params, context.root)
      assert Bundles.hold("stable") == nil
    end
  end

  defp agent(name),
    do: %{"name" => name, "definition" => "---\nmode: primary\n---\nYou are #{name}."}

  # -- a skill from a ConfigMap --------------------------------------------------

  @manifest """
  ---
  name: review
  description: How we review.
  agents: [pr-reviewer]
  ---
  Read the diff first.
  """

  defp config_map(name, data, more \\ %{}) do
    FakeCluster.put(
      Map.merge(
        %{
          "apiVersion" => "v1",
          "kind" => "ConfigMap",
          "metadata" => %{"name" => name, "namespace" => FakeCluster.namespace()},
          "data" => data
        },
        more
      )
    )
  end

  defp referencing(skill \\ %{}) do
    entry = Map.merge(%{"name" => "review", "from" => %{"configMap" => "skill-review"}}, skill)

    %{
      "schema" => 1,
      "agents" => [
        %{"name" => "pr-reviewer", "definition" => "---\nmode: primary\n---\nYou review."}
      ],
      "skills" => [entry]
    }
  end

  defp resolved_skill(channel) do
    [skill] = Bundles.current(channel).content["skills"]
    skill
  end

  defp version_of(name),
    do: get_in(FakeCluster.get("ConfigMap", name), ["metadata", "resourceVersion"])

  describe "a skill from a ConfigMap" do
    setup do
      config_map("skill-review", %{"SKILL.md" => @manifest})
      :ok
    end

    test "is read into the version, which is inline and hashed as such" do
      flux(manifest("stable", referencing()))
      assert %{"stable" => %{state: :created, problem: nil}} = pass()

      bundle = Bundles.current("stable")
      skill = resolved_skill("stable")

      assert skill["files"] == %{"SKILL.md" => @manifest}
      refute Map.has_key?(skill, "from")
      assert skill["description"] == "How we review."
      assert skill["agents"] == ["pr-reviewer"]
      assert bundle.hash == Document.hash(bundle.content)
    end

    test "an entry's own description and agents win over the frontmatter's" do
      flux(manifest("stable", referencing(%{"description" => "Ours.", "agents" => "all"})))
      pass()

      assert %{"description" => "Ours.", "agents" => "all"} = resolved_skill("stable")
    end

    test "the same skill inline and by reference is one version" do
      inline =
        referencing()
        |> put_in(["skills"], [
          %{
            "name" => "review",
            "description" => "How we review.",
            "agents" => ["pr-reviewer"],
            "files" => %{"SKILL.md" => @manifest}
          }
        ])

      flux(manifest("stable", inline))
      pass()
      assert Bundles.hold("stable").resolved_from == []

      flux(manifest("stable", referencing()))
      assert %{"stable" => %{state: :unchanged, problem: nil}} = pass()

      assert versions("stable") == [1]

      assert Bundles.hold("stable").resolved_from == [
               %{"name" => "skill-review", "resource_version" => version_of("skill-review")}
             ]
    end

    test "a ConfigMap edited alone is the next version" do
      applied = flux(manifest("stable", referencing()))
      pass()
      assert %{"stable" => %{state: :unchanged}} = pass()

      config_map("skill-review", %{"SKILL.md" => @manifest <> "Then the tests.\n"})
      assert %{"stable" => %{state: :changed, generation: generation}} = pass()
      assert generation == applied["metadata"]["generation"]

      assert versions("stable") == [2, 1]
      assert Bundles.current("stable").published_by == "system:gitops"
      assert resolved_skill("stable")["files"]["SKILL.md"] =~ "Then the tests."

      assert [event | _] = trail()
      assert event.action == "bundle.publish"

      assert event.detail["configmaps"] == [
               %{"name" => "skill-review", "resource_version" => version_of("skill-review")}
             ]
    end

    test "a ConfigMap touched without a change publishes nothing and is named at its new resource version" do
      flux(manifest("stable", referencing()))
      pass()
      before = version_of("skill-review")

      config_map("skill-review", %{"SKILL.md" => @manifest})
      assert %{"stable" => %{state: :unchanged, problem: nil}} = pass()

      assert versions("stable") == [1]
      assert version_of("skill-review") != before
      assert [%{"resource_version" => kept}] = Bundles.hold("stable").resolved_from
      assert kept == version_of("skill-review")
    end

    test "items give a key a path, and only the keys listed are taken" do
      config_map("skill-review", %{
        "SKILL.md" => @manifest,
        "check.py" => "print('ok')",
        "notes.txt" => "unlisted"
      })

      items = [
        %{"key" => "SKILL.md", "path" => "SKILL.md"},
        %{"key" => "check.py", "path" => "scripts/check.py"}
      ]

      flux(
        manifest(
          "stable",
          referencing(%{"from" => %{"configMap" => "skill-review", "items" => items}})
        )
      )

      assert %{"stable" => %{state: :created, problem: nil}} = pass()

      assert resolved_skill("stable")["files"] == %{
               "SKILL.md" => @manifest,
               "scripts/check.py" => "print('ok')"
             }
    end

    test "binaryData is a skill's assets, counted against the bundle and never against the skill" do
      big = :binary.copy(<<255, 0>>, 300 * 1024)

      config_map("skill-review", %{"SKILL.md" => @manifest}, %{
        "binaryData" => %{"template" => Base.encode64(big), "logo" => "aGk="}
      })

      items = [
        %{"key" => "SKILL.md", "path" => "SKILL.md"},
        %{"key" => "template", "path" => "assets/template.docx"}
      ]

      flux(
        manifest(
          "stable",
          referencing(%{"from" => %{"configMap" => "skill-review", "items" => items}})
        )
      )

      assert %{"stable" => %{state: :created, problem: nil}} = pass()

      skill = resolved_skill("stable")
      assert skill["files"] == %{"SKILL.md" => @manifest}
      assert skill["assets"] == %{"assets/template.docx" => Base.encode64(big)}

      # Every key under its own name where nothing picks.
      flux(manifest("stable", referencing(%{"from" => %{"configMap" => "skill-review"}})))
      pass()
      assert Map.keys(resolved_skill("stable")["assets"]) == ["logo", "template"]
    end

    test "each refusal keeps the current version and is said" do
      flux(manifest("stable", document()))
      pass()

      config_map("empty", %{})

      ns = FakeCluster.namespace()
      good = %{"key" => "SKILL.md", "path" => "SKILL.md"}

      cases = [
        {%{"configMap" => "absent"}, nil,
         "skill review: ConfigMap absent is not in the plane's namespace #{ns}"},
        {%{"configMap" => "skill-review"}, 403,
         "skill review: the plane may not read ConfigMap skill-review: apply this release's chart, whose Role lets it"},
        {%{"configMap" => "skill-review"}, 503,
         "skill review: ConfigMap skill-review could not be read (ServiceUnavailable); the next pass tries again"},
        {%{"configMap" => "empty"}, nil, "skill review: ConfigMap empty has no data"},
        {"skill-review", nil,
         "skill review: from names a ConfigMap, as {configMap: <name>}"},
        {%{}, nil, "skill review: from names a ConfigMap, as {configMap: <name>}"},
        {%{"secret" => "x"}, nil,
         "skill review: from takes configMap and items, not secret"},
        {%{"configMap" => "Skill_Review"}, nil,
         "skill review: from.configMap \"Skill_Review\" is not a ConfigMap's name"},
        {%{"configMap" => "skill-review", "items" => "SKILL.md"}, nil,
         "skill review: from.items is a list of {key, path}"},
        {%{"configMap" => "skill-review", "items" => []}, nil,
         "skill review: from.items is a list of {key, path}"},
        {%{"configMap" => "skill-review", "items" => [%{"key" => "SKILL.md"}]}, nil,
         "skill review: from.items is a list of {key, path}"},
        {%{"configMap" => "skill-review", "items" => [good, %{"key" => "no", "path" => "n"}]},
         nil, "skill review: ConfigMap skill-review has no key no"},
        {%{"configMap" => "skill-review", "items" => [good, good]}, nil,
         "skill review: from.items gives SKILL.md twice"}
      ]

      for {from, refused, sentence} <- cases do
        FakeCluster.refuse_reads("ConfigMap", refused)
        flux(manifest("stable", referencing(%{"from" => from})))

        capture_log(fn ->
          assert %{"stable" => %{state: :refused, problem: "refused", reasons: reasons}} = pass()
          assert reasons == [sentence], inspect({from, refused, reasons})
        end)

        assert Gitops.report("ConfigBundle", "stable").reasons == [sentence]
        assert versions("stable") == [1]
      end
    end

    test "from with files, or with no name, is refused, and every refusal of a resource is said" do
      both = %{
        "name" => "review",
        "from" => %{"configMap" => "skill-review"},
        "files" => %{"SKILL.md" => @manifest}
      }

      spec =
        referencing()
        |> put_in(["skills"], [both, %{"from" => %{"configMap" => "skill-review"}}])

      flux(manifest("stable", spec))

      capture_log(fn ->
        assert %{"stable" => %{state: :refused, reasons: reasons}} = pass()

        assert reasons == [
                 "skill review has both from and files: say one",
                 "a skill with from needs a name"
               ]
      end)

      assert versions("stable") == []
    end

    test "a skill over 512 KiB, with a bad path or with no SKILL.md is refused as an inline one" do
      config_map("big", %{"SKILL.md" => @manifest, "a" => String.duplicate("x", 525_000)})
      config_map("no-manifest", %{"other.md" => "x"})

      config_map("other-name", %{"SKILL.md" => "---\nname: other\n---\nx"})

      escape = [
        %{"key" => "SKILL.md", "path" => "SKILL.md"},
        %{"key" => "SKILL.md", "path" => "../escape"}
      ]

      for {from, expected} <- [
            {%{"configMap" => "big"}, "the most a skill may be is 524288"},
            {%{"configMap" => "no-manifest"}, "skill review has no SKILL.md"},
            {%{"configMap" => "other-name"}, "skill review: SKILL.md says its name is \"other\""},
            {%{"configMap" => "skill-review", "items" => escape},
             "skill review: file names must be relative: [\"../escape\"]"}
          ] do
        flux(manifest("stable", referencing(%{"from" => from})))

        capture_log(fn ->
          assert %{"stable" => %{state: :refused, reasons: [reason]}} = pass()
          assert reason =~ expected
        end)
      end

      assert versions("stable") == []
    end

    test "a read that fails is reported, and the next pass that reads it clears it" do
      flux(manifest("stable", referencing()))
      pass()

      FakeCluster.refuse_reads("ConfigMap", 503)

      capture_log(fn ->
        assert %{"stable" => %{state: :refused, reasons: [reason]}} = pass()
        assert reason =~ "could not be read (ServiceUnavailable)"
      end)

      assert Bundles.current("stable").version == 1
      assert Gitops.report("ConfigBundle", "stable")

      FakeCluster.refuse_reads("ConfigMap", nil)
      assert %{"stable" => %{state: :unchanged, problem: nil}} = pass()
      assert Gitops.report("ConfigBundle", "stable") == nil
    end

    test "admin.bundle.channels names the ConfigMaps", context do
      flux(manifest("stable", referencing()))
      flux(manifest("beta", document()))
      pass()

      assert {:ok, listed} = API.call("admin.bundle.channels", %{}, context.root)
      by = Map.new(listed, &{&1.channel, &1})

      assert by["stable"].gitops.configmaps == [
               %{"name" => "skill-review", "resource_version" => version_of("skill-review")}
             ]

      assert by["beta"].gitops.configmaps == []
    end

    test "a resource with no from reads no ConfigMap" do
      FakeCluster.refuse_reads("ConfigMap", 403)
      flux(manifest("stable", document()))

      assert %{"stable" => %{state: :created, problem: nil}} = pass()
    end
  end

  describe "the CRD" do
    setup do
      crd =
        "../../../../../charts/troupe/crds/configbundle.yaml"
        |> Path.expand(__DIR__)
        |> YamlElixir.read_from_file!()

      %{crd: crd}
    end

    test "is a namespaced ConfigBundle whose spec is the bundle document as it is", %{crd: crd} do
      assert crd["spec"]["names"]["kind"] == "ConfigBundle"
      assert crd["spec"]["names"]["shortNames"] == ["cb"]
      assert crd["spec"]["scope"] == "Namespaced"
      assert crd["spec"]["group"] == "troupe.dev"

      assert [%{"name" => "v1alpha1", "schema" => %{"openAPIV3Schema" => schema}}] =
               crd["spec"]["versions"]

      spec = schema["properties"]["spec"]

      # The document's own keys, in its own spelling, and a schema it must say.
      assert Enum.sort(Map.keys(spec["properties"])) ==
               ~w(about acp_agents agents instructions mcp_servers schema skills)

      assert spec["required"] == ["schema"]

      # Nothing a person writes is dropped before the plane can say it is wrong.
      assert spec["x-kubernetes-preserve-unknown-fields"]

      # The limit is said where `kubectl explain` shows it.
      assert spec["description"] =~ "1 MiB"
    end

    test "describes from and keeps what it is not told about", %{crd: crd} do
      [%{"schema" => %{"openAPIV3Schema" => schema}}] = crd["spec"]["versions"]

      skill = schema["properties"]["spec"]["properties"]["skills"]["items"]
      assert skill["x-kubernetes-preserve-unknown-fields"]

      from = skill["properties"]["from"]
      assert from["x-kubernetes-preserve-unknown-fields"]
      assert Enum.sort(Map.keys(from["properties"])) == ~w(configMap items)
      refute Map.has_key?(from, "required")
    end

    test "fills nothing in, since a default would be content nobody committed", %{crd: crd} do
      refute defaults?(crd), "the ConfigBundle CRD has a default"
    end

    test "a gitops plane may read them and write none, and a direct plane has no grant" do
      rbac =
        "../../../../../charts/troupe/templates/plane-rbac.yaml"
        |> Path.expand(__DIR__)
        |> File.read!()

      [gitops, direct] =
        rbac
        |> String.split("{{- if eq .Values.plane.provisioningMode \"gitops\" }}")
        |> List.last()
        |> String.split("{{- else }}")

      assert gitops =~
               ~s(resources: ["configbundles"]\n    verbs: ["get", "list", "watch"]\n)

      assert gitops =~ ~s(resources: ["configmaps"]\n    verbs: ["get"]\n)

      refute direct |> String.split("{{- end }}") |> hd() =~ "configbundles"
      refute direct |> String.split("{{- end }}") |> hd() =~ "configmaps"
    end
  end

  defp defaults?(map) when is_map(map),
    do: Map.has_key?(map, "default") or Enum.any?(Map.values(map), &defaults?/1)

  defp defaults?(list) when is_list(list), do: Enum.any?(list, &defaults?/1)
  defp defaults?(_value), do: false
end
