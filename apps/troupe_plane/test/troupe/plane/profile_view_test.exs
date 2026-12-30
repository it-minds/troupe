defmodule Troupe.Plane.ProfileViewTest do
  @moduledoc """
  `profile.get` tells a person what a profile gives a session of theirs before they start
  one, from the plane's own composition: the agents the profile's rule and their team's
  grant leave, and those they take away with whose word it was; the skills; each MCP
  server with whose access a call goes out as and whether the grant offers it; the
  profile's per-tool rules; the model; the hosts the operator lets the pods reach; the
  limits and budgets; and the team a session would belong to, picked as `session.create`
  picks it. A person who may not use the profile is told it is not found; a platform admin
  in no team that may use it sees the profile's own view, no team and no grant narrowing.

  Against the database only: no pod is needed, since nothing is placed.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{
    Admin,
    Bundles,
    FakeCluster,
    FakeWorkerProfiles,
    Fleet,
    Harness,
    Identity,
    Ledger,
    Sessions
  }

  alias Troupe.Plane.Fleet.Worker
  alias Troupe.Plane.Settings
  alias Troupe.Plane.Settings.Ladder
  alias Troupe.Protocol.{AgentCheck, AgentDefinition}

  setup do
    team =
      "engineering"
      |> team_with_grant("dev",
        name: "engineering",
        budget_micros: 50_000_000,
        github: %{"repositories" => ["acme/*"], "max_pushes" => 5, "max_attempts" => 3}
      )
      |> Ecto.Changeset.change(idle_timeout_seconds: 900, budget_period: "never")
      |> Repo.update!()

    ada = person("ada@example.test", ["engineering"])
    {:ok, ada} = Identity.set_budget(ada, 20_000_000)

    {:ok, _profile} =
      Fleet.put_profile(%{
        name: "dev",
        config_bundle_channel: "stable",
        replicas: 1,
        sessions_per_pod: 4,
        max_sessions: 6,
        budget_micros: 100_000_000,
        spec: spec()
      })

    {:ok, _bundle} = Bundles.publish("stable", bundle_content(), announce: false)

    {:ok, _} =
      Identity.grant(team, "dev", %{
        "entitlements" => [
          %{"kind" => "agent", "name" => "plan", "mode" => "deny"},
          %{"kind" => "skill", "name" => "notes", "mode" => "deny"},
          %{"kind" => "mcp_server", "name" => "warehouse", "mode" => "deny"}
        ]
      })

    {:ok, _worker} =
      Fleet.enrol(%{
        profile: "dev",
        ordinal: 0,
        pod_name: "troupe-w-dev-0",
        namespace: "troupe-w-dev",
        capacity: 4,
        active_sessions: 1
      })

    %{team: team, ada: ada}
  end

  describe "a member" do
    test "sees the agents a session gets, and those it does not with whose word it was", ctx do
      view = view!(ctx.ada)

      assert names(view["agents"]) ==
               ~w(build orchestrate pr-reviewer general helper implementer reviewer)

      assert %{"mode" => "primary", "from" => "bundle", "description" => "Reviews code"} =
               find(view["agents"], "pr-reviewer")

      assert %{"mode" => "subagent", "from" => "builtin"} = find(view["agents"], "reviewer")

      assert view["agents_not_here"] == [
               %{
                 "name" => "plan",
                 "mode" => "primary",
                 "from" => "builtin",
                 "why" => "grant",
                 "description" => find_builtin_description("plan")
               },
               %{
                 "name" => "explore",
                 "mode" => "subagent",
                 "from" => "builtin",
                 "why" => "profile",
                 "description" => find_builtin_description("explore")
               },
               %{
                 "name" => "librarian",
                 "mode" => "function",
                 "from" => "builtin",
                 "why" => "profile",
                 "description" => find_builtin_description("librarian")
               }
             ]
    end

    test "sees the function agents the harness may run there, less those the rule denies", ctx do
      view = view!(ctx.ada)

      # The harness's own jobs are in neither list a session picks from, and the
      # librarian the profile's rule denies is not among them.
      assert view["functions"] == [
               %{
                 "name" => "answer",
                 "from" => "builtin",
                 "description" => find_builtin_description("answer")
               },
               %{
                 "name" => "ask",
                 "from" => "builtin",
                 "description" => find_builtin_description("ask")
               },
               %{
                 "name" => "quick",
                 "from" => "builtin",
                 "description" => find_builtin_description("quick")
               }
             ]

      for name <- ~w(answer ask quick librarian), do: refute(find(view["agents"], name))
    end

    test "is shown the primaries profiles.list offers them, which are the ones a create allows",
         ctx do
      assert {:ok, %{"profiles" => [listed]}} = Harness.call("profiles.list", %{}, as(ctx.ada))
      view = view!(ctx.ada)

      primaries = for %{"mode" => "primary", "name" => name} <- view["agents"], do: name
      assert Enum.sort(primaries) == Enum.sort(listed["agents"])
    end

    test "sees each MCP server with whose access it calls as, and one the grant withholds", ctx do
      assert view!(ctx.ada)["tools"]["mcp"] == [
               %{
                 "name" => "jira",
                 "host" => "mcp.jira.example",
                 "access" => "yours",
                 "permission" => "ask",
                 "tools" => "all",
                 "offered" => true,
                 "why" => nil,
                 "about" => nil
               },
               %{
                 "name" => "tracker",
                 "host" => "tracker.example.test",
                 "access" => "profile",
                 "permission" => "auto",
                 "tools" => ["search", "get"],
                 "offered" => true,
                 "why" => nil,
                 "about" => nil
               },
               %{
                 "name" => "warehouse",
                 "host" => "warehouse.example.test",
                 "access" => "system",
                 "permission" => "ask",
                 "tools" => "all",
                 "offered" => false,
                 "why" => "grant",
                 "about" => nil
               }
             ]
    end

    test "reads the bundle author's about: the profile's sentence, a server's subtitle and lines",
         ctx do
      assert view!(ctx.ada)["about"] == nil

      [jira, tracker, warehouse] = bundle_content()["mcp_servers"]

      tracker =
        Map.put(tracker, "about", %{
          "summary" => "The support desk's tickets",
          "tools" => %{"search" => "Finds tickets by their words"}
        })

      content =
        bundle_content()
        |> Map.put("about", %{"summary" => "Reviews pull requests and files what it finds."})
        |> Map.put("mcp_servers", [jira, tracker, warehouse])

      {:ok, _bundle} = Bundles.publish("stable", content, announce: false)
      view = view!(ctx.ada)

      assert view["about"] == %{"summary" => "Reviews pull requests and files what it finds."}
      servers = Map.new(view["tools"]["mcp"], &{&1["name"], &1["about"]})

      assert servers == %{
               "jira" => nil,
               "tracker" => %{
                 "summary" => "The support desk's tickets",
                 "tools" => %{"search" => "Finds tickets by their words"}
               },
               "warehouse" => nil
             }
    end

    test "sees the profile's rules as tool, pattern and access, and the skills the grant leaves",
         ctx do
      view = view!(ctx.ada)

      assert view["tools"]["rules"] == [
               %{
                 "tool" => "shell",
                 "pattern" => "git push",
                 "access" => "deny",
                 "from" => "profile"
               },
               %{"tool" => "glob", "pattern" => nil, "access" => "deny", "from" => "profile"},
               %{"tool" => "mcp", "pattern" => "tracker", "access" => "ask", "from" => "profile"},
               %{"tool" => "web_fetch", "pattern" => nil, "access" => "ask", "from" => "profile"},
               %{
                 "tool" => "shell",
                 "pattern" => "mix test",
                 "access" => "allow",
                 "from" => "profile"
               }
             ]

      assert view["skills"] == ["review-checklist"]

      # What each one is, and its SKILL.md after the front matter, for the same skills.
      assert view["skill_details"] == [
               %{
                 "name" => "review-checklist",
                 "description" => "The review-checklist skill",
                 "body" => "Do it.",
                 "truncated" => false
               }
             ]
    end

    test "sees the model, and the hosts the pods may reach, deduplicated and sorted", ctx do
      view = view!(ctx.ada)

      assert view["model"] == %{
               "model" => "big",
               "small_model" => "small",
               "provider" => "openai",
               "host" => "llm.example.test",
               "key" => "profile"
             }

      assert view["reach"] == [
               "api.github.com",
               "docs.example.test",
               "llm.example.test",
               "login.example.test",
               "mcp.jira.example",
               "tracker.example.test",
               "warehouse.example.test"
             ]
    end

    test "sees the limits and the three budgets that apply to them, and the bundle pinned", ctx do
      view = view!(ctx.ada)

      assert view["limits"] == %{
               "sessions_per_pod" => 4,
               "max_sessions" => 6,
               "capacity" => 4,
               "active_sessions" => 1,
               "max_tokens" => 16_000,
               "session" => troupe_allowance(),
               "idle_seconds" => 900,
               "budgets" => %{
                 "profile" => 100_000_000,
                 "team" => 50_000_000,
                 "you" => 20_000_000,
                 "team_period" => "never"
               },
               "unpriced" => nil
             }

      bundle = Bundles.current("stable")

      assert %{"name" => "dev", "channel" => "stable", "terms" => nil} = view
      assert view["bundle_version"] == bundle.version
      assert view["bundle_hash"] == bundle.hash
    end

    test "sees the calls of the month nobody priced, from the ledger's rows", ctx do
      {:ok, _} =
        Sessions.create(%{
          id: "s-unpriced",
          owner_subject: ctx.ada.subject,
          profile: "dev",
          team_id: ctx.team.id
        })

      charge = fn id, priced, at ->
        {:ok, _} =
          Ledger.record(%{
            session_id: "s-unpriced",
            team_id: ctx.team.id,
            owner_subject: ctx.ada.subject,
            model: "qwen3-235b",
            input_tokens: 1_000,
            output_tokens: 200,
            cost_micros: 0,
            priced: priced,
            gateway_request_id: id,
            occurred_at: at
          })
      end

      now = DateTime.utc_now()
      charge.("gw-a", false, now)
      charge.("gw-b", false, now)
      charge.("gw-c", true, now)
      # Last month's is not this period's.
      charge.("gw-d", false, DateTime.add(Ledger.month_start(), -1, :day))

      assert view!(ctx.ada)["limits"]["unpriced"] == %{
               "calls" => 2,
               "tokens" => 2_400,
               "since" => DateTime.to_iso8601(Ledger.month_start())
             }
    end

    # The profile's page and the profiles screen count the same pods: a draining pod is no
    # room but its sessions still run, and one the operator removed that has gone quiet
    # counts for nothing, in either answer, however long it lingers before the sweep.
    test "counts the room as profiles.list does, a draining pod's sessions in, a gone pod out",
         ctx do
      {:ok, draining} = enrol(1, active_sessions: 2)
      Repo.update_all(from(w in Worker, where: w.id == ^draining.id), set: [draining: true])

      # Past the profile's one replica and quiet past its lease; its last flags healthy
      # and not draining, as a row could be left.
      {:ok, gone} = enrol(2, active_sessions: 3)
      quiet = DateTime.add(DateTime.utc_now(), -(Fleet.lease_timeout_ms() + 1_000), :millisecond)

      Repo.update_all(from(w in Worker, where: w.id == ^gone.id),
        set: [last_heartbeat_at: quiet]
      )
      assert Fleet.gone?(Fleet.get_worker(gone.id), Fleet.get_profile("dev"))

      limits = view!(ctx.ada)["limits"]
      assert {:ok, %{"profiles" => [listed]}} = Harness.call("profiles.list", %{}, as(ctx.ada))

      counts = ["capacity", "active_sessions"]
      assert %{"capacity" => 4, "active_sessions" => 3} = limits
      assert Map.take(listed, counts) == Map.take(limits, counts)
      assert length(listed["pods"]) == 3
    end

    # #1121: what each agent is held to. An agent's own number lowers the session's and never
    # raises it: pr-reviewer's 4000 tokens hold, implementer's 80 turns are the session's 40.
    test "sees an agent's own max_turns and max_tokens where its definition sets them", ctx do
      agents = view!(ctx.ada)["agents"]

      assert %{"max_turns" => 10, "max_tokens" => 4000} = find(agents, "pr-reviewer")
      assert %{"max_turns" => 40} = implementer = find(agents, "implementer")
      refute Map.has_key?(implementer, "max_tokens")

      build = find(agents, "build")
      refute Map.has_key?(build, "max_turns") or Map.has_key?(build, "max_tokens")
    end

    test "sees the GitHub permissions and the caps, the lower of the profile's and the team's",
         ctx do
      assert view!(ctx.ada)["github"] == %{
               "permissions" => %{"contents" => "write", "pull_requests" => "write"},
               "max_pushes" => 5,
               "max_runs" => 2,
               "max_attempts" => 3
             }
    end

    test "sees the harness's own tools, a whole-tool deny refusing one and a pattern none", ctx do
      tools = view!(ctx.ada)["harness_tools"]

      assert Enum.map(tools, & &1["name"]) == AgentCheck.harness_tools()
      assert for(%{"refused" => true, "name" => name} <- tools, do: name) == ["glob"]
    end

    test "sees whether a person's own tools are offered and whether memory may be proposed",
         ctx do
      assert %{"personal_tools" => "forbid", "memory_proposals" => true} = view!(ctx.ada)

      row = Fleet.get_profile("dev")
      spec = Map.put(row.spec, "memoryProposals", false)
      {:ok, _} = Fleet.put_profile(%{name: "dev", spec: spec})
      assert %{"memory_proposals" => false} = view!(ctx.ada)
    end

    test "has the team picked as session.create picks it: theirs alone, or the one named", ctx do
      assert %{"team" => "engineering", "teams" => ["engineering"]} = view!(ctx.ada)

      _research = team_with_grant("research", "dev", name: "research")
      both = person("ada@example.test", ["engineering", "research"])

      # Two teams may pay, and a create would ask which: no team, and the listing's set.
      assert %{"team" => nil, "teams" => ["engineering", "research"]} = view = view!(both)
      assert {:ok, %{"profiles" => [listed]}} = Harness.call("profiles.list", %{}, as(both))
      primaries = for %{"mode" => "primary", "name" => name} <- view["agents"], do: name
      assert Enum.sort(primaries) == Enum.sort(listed["agents"])
      assert view["limits"]["budgets"]["team"] == nil

      # Named, research's grant narrows nothing.
      assert {:ok, %{"team" => "research"} = research} =
               Harness.call("profile.get", %{"name" => "dev", "team" => "research"}, as(both))

      assert "plan" in names(research["agents"])

      # Named, it is that team's grant, as the session's would be.
      assert {:ok, %{"team" => "engineering"} = engineering} =
               Harness.call("profile.get", %{"name" => "dev", "team" => "engineering"}, as(both))

      refute "plan" in names(engineering["agents"])

      assert {:error, %{message: "not_found"}} =
               Harness.call("profile.get", %{"name" => "dev", "team" => "sales"}, as(both))
    end
  end

  describe "a profile that sets nothing" do
    test "states Troupe's defaults, no GitHub, and no team's numbers for an admin's view" do
      {:ok, _} = Fleet.put_profile(%{name: "bare", replicas: 1, spec: %{}})
      context = %{user: person("root@example.test", ["platform-admins"]), platform_admin?: true}
      assert {:ok, view} = Harness.call("profile.get", %{"name" => "bare"}, context)

      assert %{
               "max_tokens" => 8192,
               "session" => session,
               "idle_seconds" => 1800,
               "budgets" => %{"team_period" => nil}
             } = view["limits"]

      assert session == troupe_allowance()
      assert %{"github" => nil, "personal_tools" => "allow", "memory_proposals" => true} = view
      refute Enum.any?(view["harness_tools"], & &1["refused"])
    end

    # The number a pod is given for a session with no team, so the view and the pod agree.
    test "says the platform's idle timeout where it is asked for no team" do
      on_exit(&Settings.invalidate/0)
      {:ok, _} = Fleet.put_profile(%{name: "bare", replicas: 1, spec: %{}})
      context = %{user: person("root@example.test", ["platform-admins"]), platform_admin?: true}

      {:ok, _} = Settings.put("default_idle_timeout_seconds", "420", "root@example.test")

      Settings.invalidate()

      assert {:ok, view} = Harness.call("profile.get", %{"name" => "bare"}, context)
      assert view["team"] == nil
      assert view["limits"]["idle_seconds"] == 420

      assert view["limits"]["idle_seconds"] ==
               Ladder.idle_timeout_seconds(nil)
    end
  end

  describe "a profile that extends another" do
    setup do
      Application.put_env(:troupe_plane, :platform_admin_group, "platform")
      on_exit(fn -> Application.delete_env(:troupe_plane, :platform_admin_group) end)
      {:ok, group} = Identity.upsert_group(%{external_id: "platform", display_name: "platform"})
      {:ok, _} = Identity.enable_team(group, %{name: "platform"})
      actor = Admin.actor_for(person("root@example.test", ["platform"]))

      llm = %{
        "endpoint" => "https://llm.example.test/v1",
        "model" => "big",
        "maxTokens" => 16_000
      }

      parent = %{
        "name" => "base",
        "image" => "ghcr.io/troupe/worker:1",
        "spec" => %{"llm" => llm}
      }

      {:ok, _} = Admin.profile_put(actor, parent)
      _team = team_with_grant("analysts", "lean", name: "analysts")

      %{actor: actor, analyst: person("eve@example.test", ["analysts"])}
    end

    test "states the effort ceiling where the profile sets one, and no key where not", ctx do
      refute Map.has_key?(get!(ctx.analyst, "lean")["limits"], "max_effort")

      lean = %{"name" => "lean", "extends" => "base", "spec" => %{"llm" => %{"maxEffort" => "low"}}}
      {:ok, _} = Admin.profile_put(ctx.actor, lean)
      assert get!(ctx.analyst, "lean")["limits"]["max_effort"] == "low"
    end

    test "states the chain's output cap: a child lowers it, and cannot raise it", ctx do
      lean = fn cap ->
        %{"name" => "lean", "extends" => "base", "spec" => %{"llm" => %{"maxTokens" => cap}}}
      end

      {:ok, _} = Admin.profile_put(ctx.actor, lean.(4_000))
      assert get!(ctx.analyst, "lean")["limits"]["max_tokens"] == 4_000

      {:ok, _} = Admin.profile_put(ctx.actor, lean.(64_000))
      assert get!(ctx.analyst, "lean")["limits"]["max_tokens"] == 16_000
    end
  end

  # A profile applied to the cluster directly has no row; its resource is what its sessions
  # obey, so it is what the view says, and says it is read from there.
  describe "a profile with no row" do
    setup do
      %{root: person("root@example.test", ["platform-admins"])}
    end

    test "is composed from its resource, saying where it was read and what a row alone keeps",
         ctx do
      FakeCluster.start()

      :ok =
        FakeCluster.put(
          resource("fixing", %{
            "permissions" => %{"deny" => ["shell(curl)"]},
            "personalTools" => "forbid",
            "memoryProposals" => false,
            "llm" => %{"endpoint" => "https://models.example.test/v1", "model" => "big"},
            "egress" => %{"fqdns" => ["docs.example.test"]}
          })
        )

      assert Fleet.get_profile("fixing") == nil
      assert {:ok, view} = Harness.call("profile.get", %{"name" => "fixing"}, admin(ctx.root))

      assert view["source"] == "resource"
      assert view["not_kept"] == ["channel", "room", "budget"]
      assert view["team"] == nil
      assert view["channel"] == nil and view["bundle_version"] == nil

      assert [%{"tool" => "shell", "pattern" => "curl", "access" => "deny"}] = view["tools"]["rules"]
      assert view["personal_tools"] == "forbid"
      assert view["memory_proposals"] == false
      assert view["model"]["host"] == "models.example.test"
      assert "docs.example.test" in view["reach"]

      limits = view["limits"]
      assert limits["capacity"] == nil and limits["active_sessions"] == nil
      assert limits["sessions_per_pod"] == nil and limits["max_sessions"] == nil
      assert limits["budgets"]["profile"] == nil

      # Read, not recorded: the plane still has no row for it.
      assert Fleet.get_profile("fixing") == nil
    end

    test "is not composed for a person who may not use it, nor read from the cluster for one",
         ctx do
      FakeWorkerProfiles.start(%{"fixing" => :exit})
      bob = person("bob@example.test", [])

      assert {:error, %{message: "not_found"}} =
               Harness.call("profile.get", %{"name" => "fixing"}, as(bob))

      assert {:error, %{message: "unavailable"}} =
               Harness.call("profile.get", %{"name" => "fixing"}, admin(ctx.root))
    end

    test "says the rules cannot be known where its resource cannot be read", ctx do
      FakeWorkerProfiles.start(%{"fixing" => :exit})

      assert {:error, error} = Harness.call("profile.get", %{"name" => "fixing"}, admin(ctx.root))
      assert error.message == "unavailable"
      assert error.data.failed_reason == "profile_rules_unavailable"
      assert error.data.profile == "fixing"
      assert error.data.reason =~ "could not read the WorkerProfile fixing"
    end

    test "is not found where neither a row nor a resource has the name", ctx do
      FakeCluster.start()

      assert {:error, %{message: "not_found", data: %{profile: "nowhere"}}} =
               Harness.call("profile.get", %{"name" => "nowhere"}, admin(ctx.root))
    end

    test "is a row's view, saying so, where the plane has a row, whatever the cluster holds",
         ctx do
      FakeCluster.start()
      :ok = FakeCluster.put(resource("dev", %{"permissions" => %{"deny" => ["shell(curl)"]}}))

      assert {:ok, view} = Harness.call("profile.get", %{"name" => "dev"}, admin(ctx.root))
      assert view["source"] == "row"
      assert view["not_kept"] == []
      refute Enum.any?(view["tools"]["rules"], &(&1["pattern"] == "curl"))
      assert is_integer(view["limits"]["capacity"])
    end
  end

  describe "anybody else" do
    test "a person who may not use the profile is told it is not found" do
      bob = person("bob@example.test", [])

      assert {:error, %{message: "not_found", data: %{profile: "dev"}}} =
               Harness.call("profile.get", %{"name" => "dev"}, as(bob))
    end

    test "a platform admin in no team that may use it sees the profile's own view" do
      root = person("root@example.test", ["platform-admins"])
      context = %{user: root, platform_admin?: true}

      assert {:ok, view} = Harness.call("profile.get", %{"name" => "dev"}, context)
      assert %{"team" => nil, "teams" => []} = view

      # No grant narrows it, so what the grant took from a member is there.
      assert "plan" in names(view["agents"])
      assert Enum.all?(view["tools"]["mcp"], & &1["offered"])
      assert view["agents_not_here"] |> names() == ["explore", "librarian"]
      assert view["limits"]["budgets"]["team"] == nil

      assert {:error, %{message: "not_found"}} =
               Harness.call("profile.get", %{"name" => "nowhere"}, context)
    end

    test "a call without a name is refused saying so", ctx do
      assert {:error, %{message: "invalid_params", data: %{missing: "name"}}} =
               Harness.call("profile.get", %{}, as(ctx.ada))
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp as(user), do: %{user: user, platform_admin?: false}

  defp admin(user), do: %{user: user, platform_admin?: true}

  defp resource(name, spec) do
    %{
      "apiVersion" => "troupe.dev/v1alpha1",
      "kind" => "WorkerProfile",
      "metadata" => %{"name" => name, "namespace" => FakeCluster.namespace()},
      "spec" => Map.put(spec, "image", %{"repository" => "ghcr.io/troupe/worker", "tag" => "1"})
    }
  end

  defp enrol(ordinal, opts) do
    Fleet.enrol(%{
      profile: "dev",
      ordinal: ordinal,
      pod_name: "troupe-w-dev-#{ordinal}",
      namespace: "troupe-w-dev",
      capacity: 4,
      active_sessions: Keyword.fetch!(opts, :active_sessions)
    })
  end

  defp view!(user), do: get!(user, "dev")

  defp get!(user, name) do
    assert {:ok, view} = Harness.call("profile.get", %{"name" => name}, as(user))
    view
  end

  # The harness's allowance for each agent, which no profile sets, written out.
  defp troupe_allowance do
    %{
      "max_turns" => 40,
      "wall_clock_seconds" => 1_800,
      "max_input_tokens" => 2_000_000,
      "max_output_tokens" => 400_000,
      "max_depth" => 3
    }
  end

  defp names(agents), do: Enum.map(agents, & &1["name"])
  defp find(agents, name), do: Enum.find(agents, &(&1["name"] == name))

  defp find_builtin_description(name) do
    {:ok, parsed} =
      AgentDefinition.parse(name, Bundles.builtin_definitions()[name])

    parsed.description
  end

  defp spec do
    %{
      "agents" => %{"deny" => ["explore", "librarian"]},
      "permissions" => %{
        "deny" => ["shell(git push)", "glob"],
        "ask" => ["mcp(tracker)", "web_fetch"],
        "allow" => ["shell(mix test)"]
      },
      "llm" => %{
        "endpoint" => "https://llm.example.test/v1",
        "model" => "big",
        "smallModel" => "small",
        "secretRef" => %{"name" => "dev-llm", "key" => "api-key"},
        "maxTokens" => 16_000
      },
      "github" => %{
        "permissions" => %{"contents" => "write", "pull_requests" => "write"},
        "maxPushes" => 20,
        "maxRuns" => 2
      },
      "personalTools" => "forbid",
      "egress" => %{"fqdns" => ["docs.example.test", "api.github.com", "llm.example.test"]},
      "mcpIdentities" => [
        %{
          "server" => "warehouse",
          "clientId" => "dev-client",
          "tokenUrl" => "https://login.example.test/oauth2/token",
          "transitKey" => "troupe-w-dev.warehouse",
          "certificateThumbprint" => String.duplicate("A", 43)
        }
      ]
    }
  end

  defp bundle_content do
    %{
      "schema" => 1,
      "agents" => [
        %{
          "name" => "pr-reviewer",
          "definition" =>
            "---\ndescription: Reviews code\nmode: primary\nmax_turns: 10\nmax_tokens: 4000\n---\nYou review."
        },
        %{"name" => "helper", "definition" => "---\nmode: subagent\n---\nYou help."}
      ],
      "skills" => [skill("review-checklist"), skill("notes")],
      "mcp_servers" => [
        %{
          "name" => "jira",
          "url" => "https://mcp.jira.example/mcp",
          "credential_mode" => "person"
        },
        %{
          "name" => "tracker",
          "url" => "https://tracker.example.test/mcp",
          "credential_ref" => "TRACKER_TOKEN",
          "permission" => "auto",
          "tools" => ["search", "get"]
        },
        %{
          "name" => "warehouse",
          "url" => "https://warehouse.example.test/mcp",
          "credential_mode" => "client_credentials"
        }
      ]
    }
  end

  defp skill(name) do
    %{
      "name" => name,
      "description" => "The #{name} skill",
      "files" => %{
        "SKILL.md" => "---\nname: #{name}\ndescription: The #{name} skill\n---\nDo it."
      }
    }
  end
end
