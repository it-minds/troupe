defmodule Troupe.Plane.EffectiveBundleTest do
  @moduledoc """
  A profile that extends another has one bundle in effect (#655 slice 2): its parent's,
  with its own channel's added, composed by the plane into one document with one hash, so
  the worker still loads one bundle.

  `standard` follows `standard-channel` and `data-team` extends it on `data`, as the issue
  tells it. The pods are `FakePod`s, which hand each push to the test as it crossed the
  wire; the cluster is `FakeWorkerProfiles`, which hands back each resource the plane wrote.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{Admin, Bundles, FakePod, FakeWorkerProfiles, Fleet, Identity}
  alias Troupe.Plane.Control.{Connections, Listener}
  alias Troupe.Protocol.Bundle, as: Document

  @moduletag timeout: 60_000

  @image "ghcr.io/troupe/worker:1"

  setup do
    start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
    start_supervised!(Connections)
    start_supervised!(Troupe.Plane.Singleton)
    start_supervised!({Listener, port: 0, verify: &FakePod.verify/1})

    Application.put_env(:troupe_plane, :platform_admin_group, "platform")
    {:ok, group} = Identity.upsert_group(%{external_id: "platform", display_name: "platform"})
    {:ok, _} = Identity.enable_team(group, %{name: "platform"})
    root = person("root@example.test", ["platform"])

    on_exit(fn -> Application.delete_env(:troupe_plane, :platform_admin_group) end)

    %{actor: Admin.actor_for(root), port: Listener.port()}
  end

  defp standard do
    %{
      "name" => "standard",
      "image" => @image,
      "spec" => %{"configBundleChannel" => "standard-channel"}
    }
  end

  defp data_team do
    %{
      "name" => "data-team",
      "extends" => "standard",
      "spec" => %{"configBundleChannel" => "data"}
    }
  end

  defp standard_bundle do
    %{
      "schema" => 1,
      "agents" => [agent("lead-reviewer", "You review.")],
      "skills" => [skill("checklist")],
      "mcp_servers" => [%{"name" => "wiki", "url" => "https://wiki.example.test/mcp"}]
    }
  end

  defp data_bundle(extra \\ []) do
    %{
      "schema" => 1,
      "agents" => [agent("analyst", "You analyse.")],
      "skills" => [skill("sql")],
      "mcp_servers" =>
        [%{"name" => "warehouse", "url" => "https://warehouse.example.test/mcp"}] ++ extra
    }
  end

  defp agent(name, body),
    do: %{"name" => name, "definition" => "---\nmode: primary\n---\n#{body}"}

  defp skill(name),
    do: %{"name" => name, "files" => %{"SKILL.md" => "---\nname: #{name}\n---\nHow."}}

  defp names(content, kind), do: Enum.map(content[kind] || [], & &1["name"])

  describe "the bundle in effect" do
    test "is the parent's with the child's added, one document with one hash", context do
      FakeWorkerProfiles.start(%{"standard" => %{}, "data-team" => %{}})

      {:ok, _} = Bundles.publish("standard-channel", standard_bundle(), announce: false)
      {:ok, _} = Bundles.publish("data", data_bundle(), announce: false)

      {:ok, _} = Admin.profile_put(context.actor, standard())
      {:ok, _} = Admin.profile_put(context.actor, data_team())

      row = Fleet.get_profile("data-team")
      effective = Bundles.current(row.config_bundle_channel)
      assert effective, "data-team has no bundle in effect"

      # One document: what its pods fetch and check, by the hash a push names.
      assert effective.hash == Document.hash(effective.content)
      assert {:ok, _parsed} = Document.validate(effective.content)

      assert names(effective.content, "agents") == ["lead-reviewer", "analyst"]
      assert names(effective.content, "skills") == ["checklist", "sql"]
      assert names(effective.content, "mcp_servers") == ["wiki", "warehouse"]

      # The parent's pods still follow the parent's channel, as they did.
      assert Fleet.get_profile("standard").config_bundle_channel == "standard-channel"

      # The resource and the bundle say the same servers, so the reach and identity
      # checks read the same thing the pods are handed.
      assert Enum.map(row.spec["mcpServers"], & &1["name"]) == ["wiki", "warehouse"]

      assert Enum.map(Bundles.mcp_servers(row.config_bundle_channel), & &1["name"]) ==
               ["wiki", "warehouse"]

      # Each entry says where it came from.
      assert {:ok, got} = Admin.profile_get(context.actor, "data-team", true)
      from = Map.new(got.effective.bundle.entries, &{{&1.kind, &1.name}, &1.from})

      assert from[{"agents", "lead-reviewer"}] == "standard"
      assert from[{"agents", "analyst"}] == "data-team"
      assert from[{"mcp_servers", "wiki"}] == "standard"
      assert from[{"mcp_servers", "warehouse"}] == "data-team"
      assert got.effective.bundle.hash == effective.hash
    end

    test "a child's entry with a parent's name replaces it only with override: true, and the flag lives in the document",
         context do
      {:ok, _} = Admin.profile_put(context.actor, standard())
      {:ok, _} = Admin.profile_put(context.actor, data_team())
      {:ok, _} = Bundles.publish("standard-channel", standard_bundle(), announce: false)

      clash = %{"name" => "wiki", "url" => "https://other-wiki.example.test/mcp"}
      {:ok, _} = Bundles.publish("data", data_bundle([clash]), announce: false)

      kept = effective_servers("data-team")
      assert kept["wiki"]["url"] == "https://wiki.example.test/mcp"

      assert {:ok, got} = Admin.profile_get(context.actor, "data-team", true)

      assert Enum.any?(
               got.effective.bundle.problems,
               &(&1 =~ "say override: true on it in data's bundle to replace it")
             )

      overriding = Map.put(clash, "override", true)
      {:ok, _} = Bundles.publish("data", data_bundle([overriding]), announce: false)

      assert effective_servers("data-team")["wiki"]["url"] ==
               "https://other-wiki.example.test/mcp"

      # The channel's next publish carries the flag with the entry, so the child's server
      # still stands: nothing outside the document had to remember it.
      next = put_in(data_bundle([overriding]), ["skills"], [skill("sql"), skill("dbt")])
      {:ok, _} = Bundles.publish("data", next, announce: false)

      assert effective_servers("data-team")["wiki"]["url"] ==
               "https://other-wiki.example.test/mcp"

      # The resource agrees, and carries no flag it has no field for.
      [wiki] =
        Enum.filter(Fleet.get_profile("data-team").spec["mcpServers"], &(&1["name"] == "wiki"))

      assert wiki["url"] == "https://other-wiki.example.test/mcp"
      refute Map.has_key?(wiki, "override")
    end

    test "an override that is not true or false is refused at publish" do
      bad =
        data_bundle([
          %{"name" => "wiki", "url" => "https://w.example.test/mcp", "override" => "yes"}
        ])

      assert {:error, {:invalid_bundle, errors}} = Bundles.publish("data", bad, announce: false)
      assert Enum.any?(errors, &(&1 =~ "override is true or false"))
    end

    test "a child on its parent's channel has the parent's bundle as it is", context do
      {:ok, _} = Admin.profile_put(context.actor, standard())

      {:ok, _} =
        Admin.profile_put(context.actor, %{"name" => "data-team", "extends" => "standard"})

      {:ok, published} = Bundles.publish("standard-channel", standard_bundle(), announce: false)

      assert Fleet.get_profile("data-team").config_bundle_channel == "standard-channel"
      assert Bundles.current("standard-channel").hash == published.hash
    end

    test "says the nearest layer's about: the child's where it says one, else its parent's",
         context do
      parent = Map.put(standard_bundle(), "about", %{"summary" => "Reviews code."})
      {:ok, _} = Bundles.publish("standard-channel", parent, announce: false)
      {:ok, _} = Bundles.publish("data", data_bundle(), announce: false)
      {:ok, _} = Admin.profile_put(context.actor, standard())
      {:ok, _} = Admin.profile_put(context.actor, data_team())
      channel = Fleet.get_profile("data-team").config_bundle_channel

      assert Bundles.current(channel).content["about"] == %{"summary" => "Reviews code."}

      child = Map.put(data_bundle(), "about", %{"summary" => "Answers questions from data."})
      {:ok, _} = Bundles.publish("data", child, announce: false)

      assert %{content: %{"about" => %{"summary" => "Answers questions from data."}} = content} =
               Bundles.current(channel)

      assert {:ok, %{about: %{summary: "Answers questions from data."}}} =
               Document.validate(content)
    end
  end

  describe "an organisation's channel" do
    defp org_bundle(extra \\ %{}) do
      Map.merge(
        %{
          "schema" => 1,
          "skills" => [skill("house-style")],
          "about" => %{"summary" => "The organisation's."}
        },
        extra
      )
    end

    defp organisation(context, channel \\ "org") do
      Admin.setting_put(context.actor, "organisation_channel", channel)
    end

    defp solo(context, channel \\ "tools") do
      {:ok, _} =
        Admin.profile_put(context.actor, %{
          "name" => "solo",
          "image" => @image,
          "spec" => %{"configBundleChannel" => channel}
        })
    end

    test "lies under every profile's own, each entry saying so", context do
      {:ok, _} = Bundles.publish("tools", data_bundle(), announce: false)
      {:ok, _} = Bundles.publish("org", org_bundle(), announce: false)
      solo(context)
      assert Fleet.get_profile("solo").config_bundle_channel == "tools"

      assert {:ok, %{profiles: %{"solo" => _state}}} = organisation(context)

      assert Fleet.get_profile("solo").config_bundle_channel == "profile:solo"
      composed = Bundles.current("profile:solo").content
      assert names(composed, "skills") == ["house-style", "sql"]

      given = Map.new(composed["skills"], &{&1["name"], &1["given_by"]})
      assert given == %{"house-style" => "organisation", "sql" => nil}

      assert {:ok, got} = Admin.profile_get(context.actor, "solo", true)
      assert [%{organisation: true, profile: "the organisation", channel: "org"} | _] =
               got.effective.bundle.layers

      entry = Enum.find(got.effective.bundle.entries, &(&1.name == "house-style"))
      assert %{from: "the organisation", organisation: true} = entry
      refute Enum.find(got.effective.bundle.entries, &(&1.name == "sql"))[:organisation]

      # The sentence about one profile is not the organisation's to give.
      refute Map.has_key?(composed, "about")
    end

    test "comes first in the chain, and a nearer entry replaces one only with override: true",
         context do
      {:ok, _} = Admin.profile_put(context.actor, standard())
      {:ok, _} = Admin.profile_put(context.actor, data_team())
      {:ok, _} = Bundles.publish("standard-channel", standard_bundle(), announce: false)
      clash = %{"name" => "house-style", "files" => %{"SKILL.md" => "Ours."}}
      {:ok, _} = Bundles.publish("data", data_bundle() |> Map.put("skills", [clash]), announce: false)
      {:ok, _} = Bundles.publish("org", org_bundle(), announce: false)
      {:ok, _} = organisation(context)

      channel = Fleet.get_profile("data-team").config_bundle_channel
      assert names(Bundles.current(channel).content, "skills") == ["house-style", "checklist"]

      assert {:ok, got} = Admin.profile_get(context.actor, "data-team", true)
      assert Enum.any?(got.effective.bundle.problems, &(&1 =~ "one the organisation gives it"))

      overriding = Map.put(clash, "override", true)

      {:ok, _} =
        Bundles.publish("data", data_bundle() |> Map.put("skills", [overriding]), announce: false)

      [style, _] = Bundles.current(channel).content["skills"]
      assert style["files"]["SKILL.md"] == "Ours."
      refute Map.has_key?(style, "given_by")
    end

    test "its base lies under every profile's, and override: true replaces it", context do
      solo(context)
      {:ok, _} = Bundles.publish("tools", data_bundle(), announce: false)
      {:ok, _} = Bundles.publish("org", org_bundle(), announce: false)
      {:ok, _} = organisation(context)
      composed = fn -> Bundles.current("profile:solo").content end

      # No layer with a base: no key, so hashes that stood still stand.
      refute Map.has_key?(composed.(), "instructions")

      {:ok, _} = Bundles.publish("org", org_bundle(%{"instructions" => %{"base" => "Ours."}}))
      assert composed.()["instructions"] == %{"base" => "Ours."}

      mine = %{"base" => "Mine."}
      {:ok, _} = Bundles.publish("tools", data_bundle() |> Map.put("instructions", mine))
      assert composed.()["instructions"] == %{"base" => "Ours."}

      assert {:ok, got} = Admin.profile_get(context.actor, "solo", true)

      assert "solo's base instruction (on tools) is not used, since the organisation's is kept: " <>
               "say override: true beside it in tools's bundle to replace it" in got.effective.bundle.problems

      overriding = Map.put(mine, "override", true)
      {:ok, _} = Bundles.publish("tools", data_bundle() |> Map.put("instructions", overriding))
      assert composed.()["instructions"] == %{"base" => "Mine."}
    end

    test "a publish there reaches every profile's composed bundle", context do
      {:ok, _} = Bundles.publish("org", org_bundle(), announce: false)
      {:ok, _} = organisation(context)
      solo(context)
      {:ok, _} = Admin.profile_put(context.actor, standard())

      {:ok, _} =
        Bundles.publish("org", org_bundle(%{"skills" => [skill("house-style"), skill("legal")]}))

      for profile <- ["solo", "standard"] do
        assert "legal" in names(Bundles.current("profile:" <> profile).content, "skills")
      end
    end

    test "changing and emptying it composes again", context do
      {:ok, _} = Bundles.publish("tools", data_bundle(), announce: false)
      {:ok, _} = Bundles.publish("org", org_bundle(), announce: false)
      {:ok, _} = Bundles.publish("org2", org_bundle(%{"skills" => [skill("legal")]}), announce: false)
      solo(context)
      {:ok, _} = organisation(context)

      {:ok, %{profiles: %{"solo" => _}}} = organisation(context, "org2")
      assert names(Bundles.current("profile:solo").content, "skills") == ["legal", "sql"]

      assert {:ok, %{profiles: %{"solo" => _}}} = Admin.setting_reset(context.actor, "organisation_channel")
      assert Fleet.get_profile("solo").config_bundle_channel == "tools"
    end

    test "lies under a new profile that says no more than its name", context do
      {:ok, _} = Bundles.publish("org", org_bundle(), announce: false)
      {:ok, _} = organisation(context)
      {:ok, _} = Admin.profile_put(context.actor, %{"name" => "bare", "image" => @image})

      assert Fleet.get_profile("bare").config_bundle_channel == "profile:bare"
      assert "house-style" in names(Bundles.current("profile:bare").content, "skills")
    end

    test "stays under a profile that stops extending another", context do
      {:ok, _} = Bundles.publish("data", data_bundle(), announce: false)
      {:ok, _} = Bundles.publish("standard-channel", standard_bundle(), announce: false)
      {:ok, _} = Bundles.publish("org", org_bundle(), announce: false)
      {:ok, _} = organisation(context)
      {:ok, _} = Admin.profile_put(context.actor, standard())
      {:ok, _} = Admin.profile_put(context.actor, data_team())

      {:ok, _} =
        Admin.profile_put(context.actor, %{"name" => "data-team", "extends" => nil, "image" => @image})

      row = Fleet.get_profile("data-team")
      assert row.config_bundle_channel == "profile:data-team"
      assert "house-style" in names(Bundles.current(row.config_bundle_channel).content, "skills")
    end

    test "names no channel with nothing published, nor one the plane composes", context do
      assert {:error, %{data: %{reason: reason}}} = organisation(context, "org")
      assert reason =~ "nothing is published on org"

      assert {:error, %{data: %{reason: reserved}}} = organisation(context, "profile:solo")
      assert reserved =~ "composes for one profile"
    end

    test "a profile that names it loads it as it is", context do
      {:ok, published} = Bundles.publish("org", org_bundle(), announce: false)
      {:ok, _} = organisation(context)
      solo(context, "org")

      assert Fleet.get_profile("solo").config_bundle_channel == "org"
      assert Bundles.current("org").hash == published.hash

      assert {:ok, listed} = Admin.bundle_channels(context.actor)
      assert %{organisation: true, followers: ["solo"]} = Enum.find(listed, &(&1.channel == "org"))
      assert %{organisation: false} = Enum.find(listed, &(&1.channel == "stable"))
    end

    test "its channel's adoption counts the profiles composed from it", context do
      {:ok, org} = Bundles.publish("org", org_bundle(), announce: false)
      {:ok, _} = organisation(context)
      solo(context)

      assert {:ok, %{adoption: adoption}} = Admin.bundle_get(context.actor, "org", org.version)
      assert Enum.any?(adoption, &match?(%{profile: "solo", composed: true}, &1))
    end
  end

  describe "a composed version's number" do
    test "is above every version of the channels it is made from", context do
      for _ <- 1..3, do: {:ok, _} = Bundles.publish("data", data_bundle(), announce: false)
      {:ok, _} = Bundles.publish("standard-channel", standard_bundle(), announce: false)
      {:ok, _} = Admin.profile_put(context.actor, standard())
      {:ok, _} = Admin.profile_put(context.actor, data_team())

      channel = Fleet.get_profile("data-team").config_bundle_channel
      assert Bundles.current(channel).version == 4
    end
  end

  describe "the channels listed" do
    test "a composed profile is listed under the channel it names", context do
      {:ok, _} = Admin.profile_put(context.actor, standard())
      {:ok, _} = Admin.profile_put(context.actor, data_team())
      {:ok, _} = Bundles.publish("standard-channel", standard_bundle(), announce: false)
      {:ok, _} = Bundles.publish("data", data_bundle(), announce: false)

      assert Fleet.get_profile("data-team").config_bundle_channel == "profile:data-team"

      assert {:ok, listed} = Admin.bundle_channels(context.actor)
      by = Map.new(listed, &{&1.channel, &1.followers})

      assert by["data"] == ["data-team"]
      assert by["standard-channel"] == ["standard"]
      refute Enum.any?(Map.keys(by), &String.starts_with?(&1, "profile:"))
    end
  end

  describe "a profile's own servers" do
    defp tools(names),
      do: %{
        "schema" => 1,
        "mcp_servers" =>
          for(name <- names, do: %{"name" => name, "url" => "https://#{name}.example.test/mcp"})
      }

    defp spec_names(name), do: Enum.map(Fleet.get_profile(name).spec["mcpServers"], & &1["name"])

    test "compose with its channel's, and a publish composes them again rather than overwriting them",
         context do
      own = %{"name" => "notes", "url" => "https://notes.example.test/mcp"}

      {:ok, _} =
        Admin.profile_put(context.actor, %{
          "name" => "solo",
          "image" => @image,
          "spec" => %{"configBundleChannel" => "tools", "mcpServers" => [own]}
        })

      {:ok, _} = Bundles.publish("tools", tools(["jira"]), announce: false)
      assert spec_names("solo") == ["jira", "notes"]

      # The next publish to its channel recomputes the list: the channel's new servers, and
      # the profile's own still there.
      {:ok, _} = Bundles.publish("tools", tools(["jira", "docs"]), announce: false)
      assert spec_names("solo") == ["jira", "docs", "notes"]

      # Its pods load the same list, in one document.
      row = Fleet.get_profile("solo")

      assert names(Bundles.current(row.config_bundle_channel).content, "mcp_servers") ==
               ["jira", "docs", "notes"]

      # What it wrote is what an editor loads, and a caller that sends back the resource's
      # list does not make the channel's servers its own.
      assert {:ok, got} = Admin.profile_get(context.actor, "solo")
      assert got.spec["mcpServers"] == [own]

      {:ok, _} =
        Admin.profile_put(context.actor, %{
          "name" => "solo",
          "image" => @image,
          "spec" => %{"configBundleChannel" => "tools", "mcpServers" => row.spec["mcpServers"]}
        })

      assert Fleet.get_profile("solo").own_servers == [own]
      {:ok, _} = Bundles.publish("tools", tools(["docs"]), announce: false)
      assert spec_names("solo") == ["docs", "notes"]
    end

    test "one the profile tells who a turn is for reaches its pods saying so", context do
      told = %{
        "name" => "chat",
        "url" => "https://chat.example.test/mcp",
        "credentialMode" => "client_credentials",
        "actingFor" => true
      }

      # Said on a server it does not call as itself, it names nobody and is not carried.
      shared = %{
        "name" => "notes",
        "url" => "https://notes.example.test/mcp",
        "actingFor" => true
      }

      {:ok, _} =
        Admin.profile_put(context.actor, %{
          "name" => "solo",
          "image" => @image,
          "spec" => %{"configBundleChannel" => "tools", "mcpServers" => [told, shared]}
        })

      {:ok, _} = Bundles.publish("tools", tools(["jira"]), announce: false)
      servers = effective_servers("solo")

      assert servers["chat"]["acting_for"] == true
      assert servers["chat"]["credential_mode"] == "client_credentials"
      refute Map.has_key?(servers["notes"], "acting_for")
      refute Map.has_key?(servers["jira"], "acting_for")
    end

    test "replace a channel's server of the same name only with override: true", context do
      {:ok, _} = Bundles.publish("tools", tools(["jira"]), announce: false)
      mine = %{"name" => "jira", "url" => "https://jira.internal.example.test/mcp"}

      put = fn server ->
        Admin.profile_put(context.actor, %{
          "name" => "solo",
          "image" => @image,
          "spec" => %{"configBundleChannel" => "tools", "mcpServers" => [server]}
        })
      end

      {:ok, _} = put.(mine)

      assert [%{"url" => "https://jira.example.test/mcp"}] =
               Fleet.get_profile("solo").spec["mcpServers"]

      assert {:ok, got} = Admin.profile_get(context.actor, "solo", true)

      assert Enum.any?(
               got.effective.problems,
               &(&1 =~ "say override: true on solo's to replace it")
             )

      {:ok, _} = put.(Map.put(mine, "override", true))
      {:ok, _} = Bundles.publish("tools", tools(["jira", "docs"]), announce: false)

      assert [
               %{"name" => "jira", "url" => "https://jira.internal.example.test/mcp"} = jira,
               _docs
             ] =
               Fleet.get_profile("solo").spec["mcpServers"]

      refute Map.has_key?(jira, "override")
    end
  end

  describe "a publish anywhere in the chain" do
    test "reaches the child's pods with its new bundle in effect", context do
      {:ok, _} = Admin.profile_put(context.actor, standard())
      {:ok, _} = Admin.profile_put(context.actor, data_team())
      {:ok, _} = Bundles.publish("data", data_bundle(), announce: false)

      standard_pod = FakePod.enrol(context.port, "standard-token", "troupe-w-standard-0")
      data_pod = FakePod.enrol(context.port, "data-team-token", "troupe-w-data-team-0")
      assert standard_pod.worker_id && data_pod.worker_id

      # The child's pod enrolled with nothing loaded after its composed bundle was published,
      # so it is told that version as it enrols; the parent's channel has nothing yet.
      composed = Bundles.current(Fleet.get_profile("data-team").config_bundle_channel)
      assert [%{"bundle_hash" => at_enrolment}] = collect_pushes(1)
      assert at_enrolment == composed.hash
      refute_receive {:pushed, "config.updated", _}, 300

      # The parent's channel: its own pods get its bundle, and the child's get theirs, which
      # now has the parent's in it.
      {:ok, parent} = Bundles.publish("standard-channel", standard_bundle())

      pushes = collect_pushes(2)
      hashes = Enum.map(pushes, & &1["bundle_hash"])
      assert parent.hash in hashes

      child = Bundles.current(Fleet.get_profile("data-team").config_bundle_channel)
      assert child.hash in hashes
      assert names(child.content, "agents") == ["lead-reviewer", "analyst"]

      # The child's own channel: only its pods hear of it.
      {:ok, _} =
        Bundles.publish("data", put_in(data_bundle(), ["skills"], [skill("sql"), skill("dbt")]))

      assert [%{"bundle_hash" => hash}] = collect_pushes(1)
      newer = Bundles.current(Fleet.get_profile("data-team").config_bundle_channel)
      assert hash == newer.hash
      assert names(newer.content, "skills") == ["checklist", "sql", "dbt"]
      refute_receive {:pushed, "config.updated", _}, 300
    end

    test "a publish that changes nothing in effect pushes nothing to the child", context do
      {:ok, _} = Admin.profile_put(context.actor, standard())
      {:ok, _} = Admin.profile_put(context.actor, data_team())
      {:ok, _} = Bundles.publish("standard-channel", standard_bundle(), announce: false)
      {:ok, _} = Bundles.publish("data", data_bundle(), announce: false)
      channel = Fleet.get_profile("data-team").config_bundle_channel
      before = Bundles.current(channel)

      # Republishing the same document makes a new version of the channel and the same
      # bundle in effect: no new version of it, and nothing for the pods to do.
      {:ok, _} = Bundles.publish("data", data_bundle(), announce: false)
      assert Bundles.current(channel).version == before.version
    end
  end

  defp effective_servers(name) do
    Fleet.get_profile(name).config_bundle_channel
    |> Bundles.current()
    |> Map.fetch!(:content)
    |> Map.get("mcp_servers", [])
    |> Map.new(&{&1["name"], &1})
  end

  defp collect_pushes(count) do
    for _ <- 1..count do
      assert_receive {:pushed, "config.updated", params}, 5_000
      params
    end
  end
end
