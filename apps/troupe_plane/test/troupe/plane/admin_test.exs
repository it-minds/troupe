defmodule Troupe.Plane.AdminTest do
  @moduledoc """
  What each administrator can see and do, and what neither can.

  The done items here are mostly refusals: a team admin who sees another team's sessions,
  or any admin who can read what a session said, is a breach rather than a bug. So every
  test that grants something also checks the thing next to it is still refused.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{
    Admin,
    Audit,
    Bundles,
    FakeCluster,
    FakeWorkerProfiles,
    Fleet,
    Identity,
    Ledger,
    Sessions,
    Settings,
    Triggers
  }

  alias Troupe.Plane.Fleet.Profile
  alias Troupe.Protocol.{AgentCheck, ProviderTypes}

  @moduletag timeout: 60_000

  setup do
    Application.put_env(:troupe_plane, :platform_admin_group, "platform")
    on_exit(fn -> Application.delete_env(:troupe_plane, :platform_admin_group) end)

    engineering =
      team_with_grant("engineering", "dev", name: "engineering", budget_micros: 1_000_000)

    design = team_with_grant("design", "ux", name: "design", budget_micros: 500_000)

    {:ok, platform_group} =
      Identity.upsert_group(%{external_id: "platform", display_name: "platform"})

    {:ok, _platform_team} = Identity.enable_team(platform_group, %{name: "platform"})

    root = person("root@example.test", ["platform"])
    lead = person("lead@example.test", ["engineering"])
    member = person("member@example.test", ["engineering"])

    {:ok, _} = Identity.add_team_admin(engineering, lead.subject, root.subject)

    {:ok, _} =
      Fleet.put_profile(%{
        name: "dev",
        replicas: 2,
        sessions_per_pod: 4,
        image: "ghcr.io/troupe/worker:1"
      })

    {:ok, _} = Fleet.put_profile(%{name: "ux", replicas: 1, sessions_per_pod: 2})

    %{
      engineering: engineering,
      design: design,
      root: Admin.actor_for(root),
      lead: Admin.actor_for(lead),
      member: Admin.actor_for(member)
    }
  end

  describe "who is an administrator" do
    test "a platform admin is one by group membership", context do
      assert context.root.role == :platform_admin
      assert Admin.admin?(context.root)
    end

    test "a team admin is one by assignment, and only for their team", context do
      assert context.lead.role == :team_admin
      assert context.lead.teams == ["engineering"]
    end

    test "an ordinary member is not an administrator at all", context do
      assert context.member.role == :none
      refute Admin.admin?(context.member)

      assert {:error, error} = Admin.overview(context.member)
      assert error.message == "forbidden"
      assert error.data.required_role == "team_admin"
    end
  end

  describe "service principals and triggers" do
    test "a team admin makes a principal for their team, and the secret is shown once", context do
      assert {:ok, made} =
               Admin.principal_create(context.lead, "engineering", %{
                 "name" => "nightly-deps",
                 "description" => "the nightly dependency update",
                 "profiles" => ["dev"],
                 "sponsor" => "lead@example.test"
               })

      assert made.subject == "svc:engineering/nightly-deps"
      assert is_binary(made.secret)
      assert made.enabled

      assert {:ok, [listed]} = Admin.principals_list(context.lead, "engineering")
      refute Map.has_key?(listed, :secret)
      assert listed.profiles == ["dev"]

      # Audited, without the secret.
      assert [event] = Audit.list(kind: "principal")
      assert event.action == "principal.create"
      assert event.actor == "lead@example.test"
      refute inspect(event.detail) =~ made.secret

      # Not for another team, and not for a profile the team is not granted.
      assert {:error, error} =
               Admin.principal_create(context.lead, "design", %{
                 "name" => "x",
                 "profiles" => ["ux"]
               })

      assert error.message == "not_found"

      assert {:error, error} =
               Admin.principal_create(context.lead, "engineering", %{
                 "name" => "x",
                 "profiles" => ["ux"]
               })

      assert error.message == "invalid_params"

      assert {:error, error} =
               Admin.principal_create(context.member, "engineering", %{
                 "name" => "x",
                 "profiles" => ["dev"],
                 "sponsor" => "lead@example.test"
               })

      assert error.message == "forbidden"

      # Rotating gives a new secret; disabling ends it, and both are audited.
      assert {:ok, rotated} = Admin.principal_rotate(context.lead, made.subject)
      assert rotated.secret != made.secret

      assert {:ok, disabled} = Admin.principal_disable(context.lead, made.subject)
      refute disabled.enabled
      assert is_nil(Identity.get_user(made.subject))

      actions = Audit.list(kind: "principal") |> Enum.map(& &1.action) |> Enum.sort()
      assert actions == ["principal.create", "principal.disable", "principal.rotate"]

      # And the platform admin reaches every team's.
      assert {:ok, [_]} = Admin.principals_list(context.root, "engineering")
      assert {:ok, []} = Admin.principals_list(context.root, "design")
    end

    test "a trigger is put by team and name, updated in part, run by hand, and deleted",
         context do
      # Running one places a session, and placement is the singleton's business.
      start_supervised!(Troupe.Plane.Singleton)

      {:ok, principal} =
        Admin.principal_create(context.lead, "engineering", %{
          "name" => "bot",
          "profiles" => ["dev"],
                 "sponsor" => "lead@example.test"
        })

      definition = %{
        "team" => "engineering",
        "name" => "nightly-deps",
        "principal" => principal.subject,
        "profile" => "dev",
        "source" => %{"kind" => "schedule", "cron" => "0 3 * * 1-5"},
        "prompt_template" => "Update every dependency with a patch release available.",
        "terms" => %{"max_turns" => 25, "approvals" => "deny"},
        "notify" => ["lead@example.test"]
      }

      assert {:ok, %{trigger: trigger, changes: changes}} =
               Admin.trigger_put(context.lead, definition)

      assert trigger["name"] == "nightly-deps"
      assert trigger["enabled"]
      assert trigger["principal"] == principal.subject
      assert changes["prompt_template"]["to"] =~ "patch release"

      # A partial put keeps the rest.
      assert {:ok, %{trigger: off, changes: changes}} =
               Admin.trigger_put(context.lead, %{
                 "team" => "engineering",
                 "name" => "nightly-deps",
                 "enabled" => false
               })

      refute off["enabled"]
      assert off["prompt_template"] =~ "patch release"
      assert changes == %{"enabled" => %{"from" => true, "to" => false}}

      assert {:ok, [listed]} = Admin.triggers_list(context.lead, "engineering")
      assert listed["name"] == "nightly-deps"

      # Disabled, it will not run by hand either; enabled, with no pod, the run is
      # recorded as failed and the reason comes back.
      assert {:error, error} = Admin.trigger_run(context.lead, "engineering", "nightly-deps")
      assert error.message == "forbidden"

      {:ok, _} =
        Admin.trigger_put(context.lead, %{
          "team" => "engineering",
          "name" => "nightly-deps",
          "enabled" => true
        })

      assert {:error, error} = Admin.trigger_run(context.lead, "engineering", "nightly-deps")

      # Whichever refuses first. This team has a pound and a session reserves five, so
      # the budget is the honest answer — it used to be `capacity`, because placement ran
      # first and there were no pods, which was the right refusal for the wrong reason.
      assert error.message in ["capacity", "unavailable", "budget_exhausted"]

      assert {:ok, [run]} =
               Admin.runs_list(context.lead, team: "engineering", trigger: "nightly-deps")

      assert run["state"] == "failed"
      assert run["fired_by"] == "lead@example.test"
      assert run["trigger"] == "nightly-deps"

      # Another team's admin sees none of it.
      assert {:error, error} = Admin.triggers_list(context.lead, "design")
      assert error.message == "not_found"
      assert {:error, error} = Admin.trigger_put(context.member, definition)
      assert error.message == "forbidden"

      # Which of a person's connections a run may use is theirs alone to say.
      assert {:error, %{message: "forbidden", data: %{field: "connections"}}} =
               Admin.trigger_put(context.lead, %{
                 "team" => "engineering",
                 "name" => "nightly-deps",
                 "connections" => ["mail"]
               })

      assert {:ok, %{deleted: true}} =
               Admin.trigger_delete(context.lead, "engineering", "nightly-deps")

      assert {:ok, []} = Admin.triggers_list(context.lead, "engineering")

      actions = Audit.list(kind: "trigger") |> Enum.map(& &1.action) |> Enum.sort()

      assert actions == [
               "trigger.delete",
               "trigger.put",
               "trigger.put",
               "trigger.put",
               "trigger.run",
               "trigger.run"
             ]
    end

    test "the admin session listing takes the queue's filters", context do
      {:ok, _} =
        Sessions.create(%{
          id: "s-run",
          owner_subject: "svc:engineering/bot",
          team_id: context.engineering.id,
          profile: "dev",
          origin: %{"kind" => "trigger", "trigger" => "nightly-deps"},
          status: "waiting",
          pending_approvals: 1
        })

      _other = session!("s-person", context.engineering, "dev")

      assert {:ok, [queued]} = Admin.sessions_list(context.lead, needs_review: true)
      assert queued.id == "s-run"
      assert {:ok, [_]} = Admin.sessions_list(context.lead, status: "waiting")
      assert {:ok, [_]} = Admin.sessions_list(context.lead, trigger: "nightly-deps")
      assert {:ok, []} = Admin.sessions_list(context.lead, origin: "a2a")
    end

    # A row from before origins has none, and one may carry an origin without a kind:
    # both were a person's, and the filter for a person's sessions finds them beside the
    # ones that say so, and the filter for any other kind finds none of them.
    test "a person's sessions are those that say so and those with no kind", context do
      for {id, origin} <- [
            {"s-said", %{"kind" => "user"}},
            {"s-none", nil},
            {"s-kindless", %{"source" => "console"}},
            {"s-run", %{"kind" => "trigger", "trigger" => "nightly-deps"}}
          ] do
        {:ok, _} =
          Sessions.create(%{
            id: id,
            owner_subject: "someone@example.test",
            team_id: context.engineering.id,
            profile: "dev",
            origin: origin
          })
      end

      ids = fn opts ->
        {:ok, sessions} = Admin.sessions_list(context.lead, opts)
        sessions |> Enum.map(& &1.id) |> Enum.sort()
      end

      assert ids.(origin: "user") == ["s-kindless", "s-none", "s-said"]
      assert ids.(origin: "trigger") == ["s-run"]
      assert ids.(origin: "agent") == []
    end
  end

  describe "what a team admin sees" do
    test "their own team's sessions and no others", context do
      mine = session!("s-mine", context.engineering, "dev")
      theirs = session!("s-theirs", context.design, "ux")

      assert {:ok, sessions} = Admin.sessions_list(context.lead)
      ids = Enum.map(sessions, & &1.id)

      assert mine.id in ids
      refute theirs.id in ids

      # The platform admin sees both, which is what makes the above a scoping test rather
      # than an empty database.
      assert {:ok, all} = Admin.sessions_list(context.root)
      assert theirs.id in Enum.map(all, & &1.id)
    end

    # The console shows a person by name: an owner and an audit row's actor carry the name
    # the identity record has beside their subject, and nothing where it has none.
    test "a session's owner and an audit row's actor by name", context do
      mine = session!("s-named", context.engineering, "dev")

      assert {:ok, sessions} = Admin.sessions_list(context.lead)
      refute Map.has_key?(Enum.find(sessions, &(&1.id == mine.id)), :owner_name)

      {:ok, _} = Identity.upsert_user(%{subject: "someone@example.test", display_name: "Some One"})
      {:ok, _} = Identity.upsert_user(%{subject: "lead@example.test", display_name: "Lea Lead"})

      assert {:ok, sessions} = Admin.sessions_list(context.lead)
      row = Enum.find(sessions, &(&1.id == mine.id))
      assert row.owner == "someone@example.test"
      assert row.owner_name == "Some One"

      {:ok, _} = Admin.team_update(context.lead, "engineering", %{budget_micros: 42})
      assert {:ok, events} = Admin.audit_list(context.root)
      update = Enum.find(events, &(&1.action == "team.update"))
      assert update.actor == "lead@example.test"
      assert update.actor_name == "Lea Lead"
    end

    # The answers that name a session's owner beside the session lists: what erasing it
    # would take, and Connections' sessions whose calls go out as their owner.
    test "a session's owner by name in its erasure's preview and in Connections", context do
      mine = session!("s-named", context.engineering, "dev")

      {:ok, _} =
        Bundles.publish(
          "stable",
          %{
            "schema" => 1,
            "agents" => [],
            "skills" => [],
            "mcp_servers" => [
              %{"name" => "jira", "url" => "https://mcp.jira.example/mcp", "credential_mode" => "person"}
            ]
          },
          announce: false
        )

      assert {:ok, preview} = Admin.session_erase_preview(context.lead, mine.id)
      refute Map.has_key?(preview, :owner_name)
      assert {:ok, %{sessions: carrying}} = Admin.connections(context.lead)
      refute Map.has_key?(Enum.find(carrying, &(&1.id == mine.id)), :owner_name)

      {:ok, _} = Identity.upsert_user(%{subject: "someone@example.test", display_name: "Some One"})

      assert {:ok, preview} = Admin.session_erase_preview(context.lead, mine.id)
      assert preview.owner == "someone@example.test"
      assert preview.owner_name == "Some One"

      assert {:ok, %{sessions: carrying}} = Admin.connections(context.lead)
      assert %{owner: "someone@example.test", owner_name: "Some One"} = Enum.find(carrying, &(&1.id == mine.id))
    end

    test "their own team's spend and no others", context do
      assert {:ok, overview} = Admin.overview(context.lead)
      assert Enum.map(overview.teams, & &1.name) == ["engineering"]

      assert {:ok, everything} = Admin.overview(context.root)
      assert "design" in Enum.map(everything.teams, & &1.name)
    end

    # The overview renders reserved spend, and every earlier test here ran against a team
    # with nothing reserved — where the bug was invisible, because `Enum.map` over an
    # empty map is `[]` and sums to zero. One open reservation is all it took: the page
    # answered 500 for every admin as soon as a single session was running.
    test "spend is still readable once a team has budget reserved", context do
      {:ok, _reservation} =
        Ledger.reserve(context.engineering.id, "s-running", "lead@example.test", 5_000_000)

      assert {:ok, overview} = Admin.overview(context.lead)
      assert [%{name: "engineering", reserved_micros: 5_000_000}] = overview.teams

      # And it is a sum over the open ones, not the first or the last.
      {:ok, _second} =
        Ledger.reserve(context.engineering.id, "s-also-running", "lead@example.test", 2_500_000)
      assert {:ok, more} = Admin.overview(context.lead)
      assert [%{reserved_micros: 7_500_000}] = more.teams

      # A released promise is not an outstanding one.
      :ok = Ledger.release(context.engineering.id, "s-running")
      assert {:ok, after_release} = Admin.overview(context.lead)
      assert [%{reserved_micros: 2_500_000}] = after_release.teams
    end

    # A call nobody priced is charged zero, as a free one is; the overview and the profile's
    # page say how many there were this period rather than let the spend read as nothing.
    test "says the calls nobody priced, per team and on the profile", context do
      assert {:ok, %{teams: [%{unpriced_calls: 0}]}} = Admin.overview(context.lead)
      assert {:ok, %{budget: %{unpriced: nil}}} = Admin.profile_get(context.root, "dev")

      {:ok, _} =
        Sessions.create(%{
          id: "s-unpriced",
          owner_subject: "member@example.test",
          profile: "dev",
          team_id: context.engineering.id
        })

      for {id, priced} <- [{"gw-1", false}, {"gw-2", false}, {"gw-3", true}] do
        {:ok, _} =
          Ledger.record(%{
            session_id: "s-unpriced",
            team_id: context.engineering.id,
            owner_subject: "member@example.test",
            model: "qwen3-235b",
            input_tokens: 300,
            output_tokens: 50,
            cost_micros: 0,
            priced: priced,
            gateway_request_id: id
          })
      end

      assert {:ok, %{teams: [%{name: "engineering", unpriced_calls: 2, spent_micros: 0}]}} =
               Admin.overview(context.lead)

      assert {:ok, %{budget: %{unpriced: unpriced}}} = Admin.profile_get(context.root, "dev")
      assert %{calls: 2, tokens: 700, since: since} = unpriced
      assert since == DateTime.to_iso8601(Ledger.month_start())

      assert {:ok, [%{members: members}]} = Admin.teams_list(context.lead)
      assert %{unpriced_calls: 2} = Enum.find(members, &(&1.subject == "member@example.test"))
    end

    test "only the profiles their team is granted", context do
      assert {:ok, profiles} = Admin.profiles_list(context.lead)
      assert Enum.map(profiles, & &1.name) == ["dev"]

      assert {:ok, all} = Admin.profiles_list(context.root)
      assert Enum.sort(Enum.map(all, & &1.name)) == ["dev", "ux"]
    end

    test "another team is not found rather than forbidden", context do
      # Whether a team exists is itself something a person who may not see it should not
      # learn.
      assert {:error, error} = Admin.team_update(context.lead, "design", %{budget_micros: 0})
      assert error.message == "not_found"
    end

    test "their own team's settings are theirs to change", context do
      assert {:ok, %{team: team, changes: changes}} =
               Admin.team_update(context.lead, "engineering", %{budget_micros: 2_000_000})

      assert team.budget_micros == 2_000_000
      assert changes["budget_micros"] == %{"from" => 1_000_000, "to" => 2_000_000}
    end

    test "but a grant is not", context do
      assert {:error, error} = Admin.team_grant(context.lead, "engineering", "ux")
      assert error.data.required_role == "platform_admin"

      assert {:error, profile} = Admin.profile_put(context.lead, %{name: "new", replicas: 1})
      assert profile.data.required_role == "platform_admin"
    end
  end

  describe "what a team update takes" do
    # `admin.team.update` declares a team's settings, and the team's changeset casts the
    # whole row: its name, the group it was enabled from, when and by whom. The method
    # takes the settings it declares and leaves the rest of the row as it was, for either
    # role, the way every admin method leaves a key it does not declare.
    test "the settings it declares, and nothing else of the row", context do
      before = Identity.get_team("engineering")

      for actor <- [context.lead, context.root] do
        assert {:ok, %{team: team}} =
                 Admin.team_update(actor, "engineering", %{
                   "budget_micros" => 3_000_000,
                   "name" => "renamed",
                   "group_id" => context.design.group_id,
                   "enabled_at" => ~U[2020-01-01 00:00:00.000000Z],
                   "enabled_by" => "someone-else@example.test"
                 })

        assert team.name == "engineering"
        assert team.budget_micros == 3_000_000
      end

      after_update = Identity.get_team("engineering")
      assert after_update.group_id == before.group_id
      assert after_update.enabled_at == before.enabled_at
      assert after_update.enabled_by == before.enabled_by
      assert Identity.get_team("renamed") == nil
    end

    test "and the same by atom keys, as the console sends them", context do
      assert {:ok, %{team: team}} =
               Admin.team_update(context.lead, "engineering", %{
                 pins_allowed: false,
                 name: "renamed"
               })

      assert team.name == "engineering"
      refute team.pins_allowed
      assert Identity.get_team("renamed") == nil
    end

    test "which are the ones its schema declares" do
      alias Troupe.Plane.Admin.API

      declared =
        for argument <- API.method("admin.team.update").arguments,
            argument.name == "attrs",
            property <- argument.properties,
            do: property.name

      assert declared -- Admin.team_keys() == []
      refute Enum.any?(~w(name group_id enabled_at enabled_by), &(&1 in Admin.team_keys()))
    end

    test "and enabling one sets its name and settings, not its record", context do
      {:ok, group} = Identity.upsert_group(%{external_id: "research", display_name: "research"})

      assert {:ok, team} =
               Admin.team_enable(context.root, "research", %{
                 "name" => "research",
                 "budget_micros" => 7_000_000,
                 "group_id" => context.design.group_id,
                 "enabled_at" => ~U[2020-01-01 00:00:00.000000Z]
               })

      assert team.name == "research"
      assert team.budget_micros == 7_000_000

      row = Identity.get_team("research")
      assert row.group_id == group.id
      assert DateTime.compare(row.enabled_at, ~U[2020-01-01 00:00:00.000000Z]) == :gt
      assert row.enabled_by == context.root.subject
    end
  end

  # What the plane's own console pages for these once proved, kept as answers now that the
  # console draws them: the console is an API client, so the claims are about what the
  # plane answers.
  describe "what the console's areas read" do
    test "every host anything dials, against the policy that decides, with where it was declared",
         context do
      Application.put_env(:troupe_plane, :egress_allowed, fn host -> host == "ok.example" end)
      on_exit(fn -> Application.delete_env(:troupe_plane, :egress_allowed) end)

      {:ok, _} =
        Fleet.put_profile(%{
          name: "dev",
          spec: %{"egress" => %{"fqdns" => ["ok.example", "refused.example"]}}
        })

      assert {:ok, answer} = Admin.integrations(context.lead)

      assert %{host: "ok.example", from: "dev", allowed: true} in answer.egress
      assert %{host: "refused.example", from: "dev", allowed: false} in answer.egress
    end

    test "a notification target is checked again rather than trusted", context do
      {:ok, principal} =
        Admin.principal_create(context.lead, "engineering", %{
          "name" => "nightly-bot",
          "profiles" => ["dev"],
          "sponsor" => "lead@example.test"
        })

      {:ok, _} =
        Triggers.put(
          context.engineering,
          %{
            "name" => "nightly",
            "principal" => principal.subject,
            "profile" => "dev",
            "source" => %{"kind" => "schedule", "cron" => "0 3 * * *"},
            "prompt_template" => "Update every dependency.",
            "notify_url" => "https://hooks.example/troupe"
          },
          "root"
        )

      assert {:ok, %{notify: [target]}} = Admin.integrations(context.lead)

      assert target == %{
               team: "engineering",
               trigger: "nightly",
               url: "https://hooks.example/troupe",
               refusal: nil
             }

      # A team admin sees their own teams' targets and no other's.
      assert {:ok, %{notify: []}} =
               Admin.integrations(%{context.lead | teams: ["design"]})
    end

    test "the identity check asks about the group given, not the one stored", context do
      assert {:ok, nobody} = Admin.identity_check(context.root, "nobody-carries-this")
      assert nobody.group == "nobody-carries-this"
      refute nobody.ok
      assert List.last(nobody.checks).detail =~ "never arrived in the"

      assert {:ok, platform} = Admin.identity_check(context.root, "platform")
      assert List.last(platform.checks).ok
      assert List.last(platform.checks).detail =~ "including you."
      # A count says its noun in the right number, not both.
      assert List.last(platform.checks).detail =~ ~r/\A(1 person known here carries|\d+ people known here carry) platform /
    end

    test "a profile's choices are the protocol's provider types and the plane's size classes",
         context do
      assert {:ok, choices} = Admin.profile_choices(context.lead)

      assert Enum.map(choices.provider_types, & &1["name"]) == ProviderTypes.named()
      assert Enum.map(choices.size_classes, & &1.name) == Admin.size_classes()
      assert Enum.all?(choices.size_classes, &(&1.summary != "" and &1.sessions_per_worker > 0))

      assert {:error, %{message: "forbidden"}} = Admin.profile_choices(context.member)
    end
  end

  describe "what no administrator can do" do
    test "read what a session said", context do
      session = session!("s-private", context.engineering, "dev")

      assert {:ok, listed} = Admin.sessions_list(context.root)
      rendered = Enum.find(listed, &(&1.id == session.id))
      assert rendered

      # Metadata, and the absence of everything else. A field that carried content would
      # show up here as a key nobody expected.
      assert rendered.id == session.id
      assert Map.keys(rendered) |> Enum.sort() == expected_session_keys()
      refute Map.has_key?(rendered, :events)
      refute Map.has_key?(rendered, :content)
    end

    test "edit who is in a team", context do
      assert {:ok, [team]} = Admin.teams_list(context.lead)

      # Members are shown and the list is read-only: it comes from the identity provider.
      # Each carries their own spend ceiling, which is Troupe's and not the provider's.
      assert "member@example.test" in Enum.map(team.members, & &1.subject)
      refute function_exported?(Admin, :team_members_set, 3)
      refute function_exported?(Admin, :team_member_add, 3)
    end
  end

  describe "the audit trail" do
    test "every change is recorded with the actor and a diff", context do
      {:ok, _} = Admin.team_update(context.lead, "engineering", %{budget_micros: 42})
      {:ok, _} = Admin.team_grant(context.root, "engineering", "ux")

      assert {:ok, events} = Admin.audit_list(context.root)
      actions = Enum.map(events, & &1.action)

      assert "team.update" in actions
      assert "team.grant" in actions

      update = Enum.find(events, &(&1.action == "team.update"))
      assert update.actor == "lead@example.test"
      assert update.subject_id == "engineering"
      assert update.detail["budget_micros"]["to"] == 42

      grant = Enum.find(events, &(&1.action == "team.grant"))
      assert grant.actor == "root@example.test"
      assert grant.detail["profile"] == "ux"
    end

    test "a refused change records nothing", context do
      before = length(Audit.list())

      assert {:error, _} = Admin.team_update(context.lead, "design", %{budget_micros: 0})
      assert {:error, _} = Admin.team_grant(context.lead, "engineering", "ux")

      assert length(Audit.list()) == before
    end

    test "it is newest first, and can be narrowed", context do
      {:ok, _} = Admin.team_update(context.root, "engineering", %{budget_micros: 1})
      {:ok, _} = Admin.team_update(context.root, "design", %{budget_micros: 2})

      assert {:ok, [newest | _]} = Admin.audit_list(context.root)
      assert newest.subject_id == "design"

      assert {:ok, narrowed} = Admin.audit_list(context.root, subject_id: "engineering")
      assert Enum.all?(narrowed, &(&1.subject_id == "engineering"))
    end

    test "a field set from nothing, or cleared to nothing, is in the diff", _context do
      # The case an assignment-as-filter silently dropped: both directions of nil.
      assert Audit.diff(%{"image" => nil}, %{"image" => "ghcr.io/x:1"}) == %{
               "image" => %{"from" => nil, "to" => "ghcr.io/x:1"}
             }

      assert Audit.diff(%{"image" => "ghcr.io/x:1"}, %{"image" => nil}) == %{
               "image" => %{"from" => "ghcr.io/x:1", "to" => nil}
             }

      # And a key only one side has at all.
      assert Audit.diff(%{}, %{"replicas" => 3}) == %{"replicas" => %{"from" => nil, "to" => 3}}
      assert Audit.diff(%{"replicas" => 3}, %{}) == %{"replicas" => %{"from" => 3, "to" => nil}}
    end

    test "atom keys and string keys are the same field", _context do
      # A struct on one side and a form's params on the other is the normal case, and a
      # diff that called those different fields would report every field as changed.
      assert Audit.diff(%{replicas: 2}, %{"replicas" => 2}) == %{}

      assert Audit.diff(%{replicas: 2}, %{"replicas" => 5}) == %{
               "replicas" => %{"from" => 2, "to" => 5}
             }
    end

    test "a secret value that reached a detail is redacted", _context do
      # The plane does not hold secret values, so this should never fire. It firing is a
      # bug report — and it is better for it to be a redacted one.
      {:ok, event} =
        Audit.record("someone@example.test", "profile.put", "dev", %{
          "image" => "ghcr.io/x:1",
          "llm_api_key" => "sk-the-real-thing",
          "llm_secret_ref" => "troupe-llm-key"
        })

      assert event.detail["image"] == "ghcr.io/x:1"
      assert event.detail["llm_api_key"] == "[redacted]"

      # A *reference* is a name, not a value, and is left alone: redacting it would hide
      # the thing an operator most needs to see.
      assert event.detail["llm_secret_ref"] == "troupe-llm-key"
    end

    # An ordinary profile's diff names `secretRef.key`, `tokenUrl` and `transitKey`, which
    # are names and addresses, and every save logged an error for redacting them.
    test "redacting what a name looks like is not logged as an error", _context do
      log =
        ExUnit.CaptureLog.capture_log([level: :info], fn ->
          {:ok, _event} =
            Audit.record("someone@example.test", "profile.put", "dev", %{
              "spec.llm" => %{
                "from" => nil,
                "to" => %{"secretRef" => %{"name" => "llm", "key" => "api-key"}}
              },
              "spec.mcpIdentities" => %{
                "from" => nil,
                "to" => [
                  %{
                    "tokenUrl" => "https://login.example.test/token",
                    "transitKey" => "troupe-w-identity-dev.jira"
                  }
                ]
              }
            })
        end)

      refute log =~ "redacted"
    end
  end

  describe "config bundles" do
    test "a platform admin publishes and retires; a team admin does neither", context do
      assert {:ok, published} =
               Admin.bundle_publish(context.root, "stable", %{"agents" => ["build"]})

      assert published.version == 1

      assert {:ok, [listed]} = Admin.bundles_list(context.lead, "stable")
      assert listed.hash == published.hash

      assert {:error, error} = Admin.bundle_publish(context.lead, "stable", %{})
      assert error.data.required_role == "platform_admin"

      assert {:ok, retired} = Admin.bundle_retire(context.root, "stable", 1)
      assert retired.retired_at
      assert Bundles.current("stable") == nil
    end

    test "an invalid bundle is refused with every error, and can be checked first", context do
      bad = %{
        "schema" => 1,
        "agents" => [
          %{"name" => "Reviewer!", "definition" => "Hi"},
          %{"name" => "odd", "definition" => "---\nmode: sideways\n---\nHi"}
        ]
      }

      assert {:error, error} = Admin.bundle_validate(context.root, bad)
      assert error.message == "invalid_params"
      assert error.data.reason == "invalid bundle"
      assert length(error.data.errors) == 2
      assert Enum.any?(error.data.errors, &(&1 =~ "Reviewer!"))
      assert Enum.any?(error.data.errors, &(&1 =~ "bad_mode"))

      # Checking publishes nothing, and publishing the same document fails the same way.
      assert Admin.bundles_list(context.root, "stable") == {:ok, []}
      assert {:error, ^error} = Admin.bundle_publish(context.root, "stable", bad)

      good = %{
        "schema" => 1,
        "mcp_servers" => [%{"name" => "jira", "url" => "https://mcp.jira.example/mcp"}]
      }

      assert {:ok, checked} = Admin.bundle_validate(context.root, good)
      assert checked.ok
      assert checked.summary["mcp_servers"] == ["jira"]

      # A team admin cannot check, because they cannot publish.
      assert {:error, refused} = Admin.bundle_validate(context.lead, good)
      assert refused.data.required_role == "platform_admin"
    end

    # One format, one validator, three writers (#594): a bundle's agent the daemon's
    # `agents.validate` would refuse is refused here in the daemon's own words.
    test "a draft's agent is held to the daemon's rules, in its words, and checked alone first",
         context do
      definition =
        "---\ndescription: Reviews\nmode: primary\ncolour: blue\ntools: [read_file, reed_file]\n---\nYou review.\n"

      daemon = AgentCheck.check(definition, name: "triager")
      refute daemon.ok

      assert {:ok, checked} = Admin.agent_check(context.root, "triager", definition)
      assert checked == daemon
      assert Enum.map(checked.errors, & &1.field) == ["colour", "tools"]
      assert Enum.find(checked.errors, &(&1.field == "tools")).message =~ "reed_file is not a tool"

      draft = %{"schema" => 1, "agents" => [%{"name" => "triager", "definition" => definition}]}

      assert {:error, error} = Admin.bundle_validate(context.root, draft)
      assert error.data.errors == Enum.map(daemon.errors, &"agent triager: #{&1.message}")
      assert {:error, ^error} = Admin.bundle_preview(context.root, "stable", draft)
      assert {:error, ^error} = Admin.bundle_publish(context.root, "stable", draft)
      assert Admin.bundles_list(context.root, "stable") == {:ok, []}

      # What only a session's harness knows is a warning here as there: a model, and an MCP
      # server's tool.
      fine =
        "---\ndescription: Reviews\nmode: primary\nmodel: big\ntools: [read_file, mcp.jira.search]\n---\nYou review.\n"

      assert {:ok, %{ok: true, warnings: warnings}} = Admin.agent_check(context.root, "triager", fine)
      assert Enum.map(warnings, & &1.field) == ["tools", "model"]

      assert {:ok, _} =
               Admin.bundle_validate(context.root, %{
                 "schema" => 1,
                 "agents" => [%{"name" => "triager", "definition" => fine}]
               })

      assert {:error, refused} = Admin.agent_check(context.lead, "triager", fine)
      assert refused.data.required_role == "platform_admin"
    end

    # The builder's profile-first view (#594): a profile's agents as its bundle in effect
    # has them, with the fields the builder edits, and which teams may run each.
    test "a profile's agents are its bundle's in effect, with their fields, definitions and " <>
           "the teams that may run each",
         context do
      triager =
        "---\ndescription: Triages\nmode: primary\nmodel: big\nmax_turns: 7\n" <>
          "tools: [read_file, delegate, finish]\npermissions:\n  shell: deny\n---\nYou triage.\n"

      digger = "---\ndescription: Digs\nmode: subagent\ntools: [read_file, grep]\n---\nYou dig.\n"

      assert {:ok, _} =
               Admin.bundle_publish(context.root, "stable", %{
                 "schema" => 1,
                 "agents" => [
                   %{"name" => "triager", "definition" => triager},
                   %{"name" => "digger", "definition" => digger}
                 ]
               })

      # The design team is granted dev too, narrowed to another agent.
      {:ok, grant} = Identity.grant(context.design, "dev")
      {:ok, _} = Identity.put_entitlements(grant, [%{kind: "agent", name: "other"}])

      assert {:ok, view} = Admin.profile_agents(context.root, "dev")
      assert view.profile == "dev"
      assert view.channel == "stable"
      assert view.teams == ["design", "engineering"]

      assert %{
               mode: "primary",
               description: "Triages",
               model: "big",
               max_turns: 7,
               permissions: %{"shell" => "deny"},
               delegate: ["digger"],
               from: "dev",
               channel: "stable",
               builtin: false,
               definition: ^triager
             } = row = Enum.find(view.agents, &(&1.name == "triager"))

      assert row.teams == [%{team: "design", may: false}, %{team: "engineering", may: true}]
      assert %{mode: "subagent", delegate: nil} = Enum.find(view.agents, &(&1.name == "digger"))

      # The built-in primaries the profile offers beside its own, to copy rather than edit,
      # and every agent Troupe ships, with its file.
      assert %{builtin: true, channel: nil} = Enum.find(view.agents, &(&1.name == "build"))
      assert Enum.map(view.builtins, & &1.name) == Bundles.builtin_agents()
      assert Enum.all?(view.builtins, &String.starts_with?(&1.definition, "---"))

      assert {:error, %{message: "not_found"}} = Admin.profile_agents(context.root, "nope")
      assert {:error, refused} = Admin.profile_agents(context.lead, "dev")
      assert refused.data.required_role == "platform_admin"
    end

    # A bundle's skill reaches an agent by the agent's own `skills:` or by the skill's
    # `agents` (#886); each row says which it may load, so a gap is seen before a session.
    test "each agent of a profile says which of its bundle's skills it loads", context do
      skill = fn name, agents ->
        %{"name" => name, "files" => %{"SKILL.md" => "Do it well."}}
        |> then(&if(agents, do: Map.put(&1, "agents", agents), else: &1))
      end

      triager = "---\ndescription: Triages\nmode: primary\nskills: [triage-notes]\n---\nYou triage.\n"

      assert {:ok, _} =
               Admin.bundle_publish(context.root, "stable", %{
                 "schema" => 1,
                 "agents" => [%{"name" => "triager", "definition" => triager}],
                 "skills" => [
                   skill.("triage-notes", nil),
                   skill.("house-style", "all"),
                   skill.("build-only", ["build"])
                 ]
               })

      assert {:ok, view} = Admin.profile_agents(context.root, "dev")
      loads = Map.new(view.agents, &{&1.name, &1.loads})

      assert loads["triager"] == ["house-style", "triage-notes"]
      assert loads["build"] == ["build-only", "house-style"]
      assert loads["plan"] == ["house-style"]
      assert view.skills == ["build-only", "house-style", "triage-notes"]

      # A name that is neither the bundle's agent nor one Troupe ships is refused by name.
      typo = %{
        "schema" => 1,
        "skills" => [skill.("house-style", ["biuld", "plan"])]
      }

      assert {:error, error} = Admin.bundle_validate(context.root, typo)
      assert [message] = error.data.errors
      assert message =~ "skill house-style"
      assert message =~ "biuld"
      refute message =~ "plan"
      assert {:error, ^error} = Admin.bundle_publish(context.root, "stable", typo)
    end

    test "a model is picked from the ones the plane knows a provider serves, each with why",
         context do
      {:ok, _} =
        Fleet.put_profile(%{
          name: "dev",
          replicas: 2,
          sessions_per_pod: 4,
          spec: %{
            "llm" => %{
              "provider" => "anthropic",
              "model" => "claude-own",
              "endpoint" => "https://llm.example.test"
            }
          }
        })

      Settings.put("client_model_cheap", "claude-cheap", "root@example.test")

      assert {:ok, _} =
               Admin.bundle_publish(context.root, "stable", %{
                 "schema" => 1,
                 "agents" => [
                   %{
                     "name" => "triager",
                     "definition" => "---\nmode: primary\nmodel: claude-named\n---\nGo.\n"
                   }
                 ]
               })

      session = session!("s-model", context.engineering, "dev")

      {:ok, _} =
        Ledger.record(%{
          session_id: session.id,
          team_id: context.engineering.id,
          owner_subject: "member@example.test",
          model: "claude-ran",
          cost_micros: 1,
          gateway_request_id: "s-model-1"
        })

      assert {:ok, %{models: models}} = Admin.profile_choices(context.lead, "dev")

      assert models == [
               %{name: "claude-cheap", why: "a model the organisation gives people's machines"},
               %{name: "claude-named", why: "a model an agent of its bundle names"},
               %{name: "claude-own", why: "the profile's model"},
               %{name: "claude-ran", why: "a model this profile's sessions have run on"}
             ]

      assert {:ok, %{models: plane}} = Admin.profile_choices(context.lead)
      assert Enum.map(plane, & &1.name) == ["claude-cheap", "claude-ran"]
      assert {:error, %{message: "not_found"}} = Admin.profile_choices(context.lead, "nope")
    end

    test "one version comes back in full, with its summary and who has it", context do
      good = %{
        "schema" => 1,
        "agents" => [
          %{
            "name" => "pr-reviewer",
            "definition" => "---\nmode: primary\ndescription: Reviews\n---\nGo."
          }
        ],
        "mcp_servers" => [
          %{
            "name" => "jira",
            "url" => "https://mcp.jira.example/mcp",
            "credential_ref" => "JIRA_TOKEN"
          }
        ]
      }

      assert {:ok, published} = Admin.bundle_publish(context.root, "stable", good)
      assert published.summary["agents"] == ["pr-reviewer"]

      assert {:ok, shown} = Admin.bundle_get(context.lead, "stable", published.version)
      assert shown.hash == published.hash
      assert shown.content == good
      assert [%{name: "pr-reviewer", mode: :primary, description: "Reviews"}] = shown.detail.agents

      assert [%{name: "jira", secret: "troupe-mcp-jira", credential_ref: "JIRA_TOKEN"}] =
               shown.detail.mcp_servers

      assert [%{profile: "dev"}, %{profile: "ux"}] = shown.adoption

      assert {:error, missing} = Admin.bundle_get(context.root, "stable", 9)
      assert missing.message == "not_found"
    end

    # A preview says what a definition changes, not only which names come and go: a model
    # changed under the same names is a line of its own, and the same document is nothing.
    test "a preview diffs the definitions, field by field, under unchanged names", context do
      agent = fn model ->
        "---\ndescription: Triages\nmode: primary\nmodel: #{model}\n---\nYou triage.\n"
      end

      document = fn model, url, skill_text ->
        %{
          "schema" => 1,
          "agents" => [%{"name" => "triager", "definition" => agent.(model)}],
          "skills" => [
            %{
              "name" => "notes",
              "files" => %{"SKILL.md" => "---\nname: notes\n---\n" <> skill_text}
            }
          ],
          "mcp_servers" => [%{"name" => "jira", "url" => url}]
        }
      end

      published = document.("big", "https://mcp.jira.example/mcp", "Take notes.")
      assert {:ok, _} = Admin.bundle_publish(context.root, "stable", published)

      assert {:ok, same} = Admin.bundle_preview(context.root, "stable", published)
      assert same.changes == %{}

      draft = document.("small", "https://mcp.jira.example/v2", "Take short notes.")
      assert {:ok, preview} = Admin.bundle_preview(context.root, "stable", draft)

      assert preview.changes == %{
               "agents.triager.model" => %{"from" => "big", "to" => "small"},
               "mcp_servers.jira.url" => %{
                 "from" => "https://mcp.jira.example/mcp",
                 "to" => "https://mcp.jira.example/v2"
               },
               "skills.notes.files.SKILL.md" => %{
                 "from" => "---\nname: notes\n---\nTake notes.",
                 "to" => "---\nname: notes\n---\nTake short notes."
               }
             }

      assert preview.removed == []

      # A name that comes or goes is said as it was, and not again field by field.
      renamed = %{draft | "agents" => [%{"name" => "sorter", "definition" => agent.("big")}]}
      assert {:ok, moved} = Admin.bundle_preview(context.root, "stable", renamed)
      assert moved.changes["agents"] == %{"from" => ["triager"], "to" => ["sorter"]}
      refute Enum.any?(Map.keys(moved.changes), &String.starts_with?(&1, "agents."))
    end

    test "about is checked as publishing checks it, and a preview says what it changes",
         context do
      server = fn about ->
        %{
          "name" => "jira",
          "url" => "https://mcp.jira.example/mcp",
          "tools" => ["search_issues"],
          "about" => about
        }
      end

      document = fn summary, about ->
        %{"schema" => 1, "about" => %{"summary" => summary}, "mcp_servers" => [server.(about)]}
      end

      typo = document.("Files issues.", %{"tools" => %{"serch_issues" => "Finds issues"}})
      assert {:error, error} = Admin.bundle_validate(context.root, typo)
      assert error.data.reason == "invalid bundle"

      assert error.data.errors == [
               "mcp server jira: about.tools names serch_issues, which its tools do not carry"
             ]

      assert {:error, ^error} = Admin.bundle_publish(context.root, "stable", typo)

      published = document.("Files issues.", %{"summary" => "The issue tracker"})
      assert {:ok, _} = Admin.bundle_publish(context.root, "stable", published)

      draft =
        document.("Files and triages issues.", %{
          "summary" => "The team's issue tracker",
          "tools" => %{"search_issues" => "Finds issues by their words"}
        })

      assert {:ok, preview} = Admin.bundle_preview(context.root, "stable", draft)

      assert preview.changes == %{
               "about.summary" => %{"from" => "Files issues.", "to" => "Files and triages issues."},
               "mcp_servers.jira.about.summary" => %{
                 "from" => "The issue tracker",
                 "to" => "The team's issue tracker"
               },
               "mcp_servers.jira.about.tools.search_issues" => %{
                 "from" => nil,
                 "to" => "Finds issues by their words"
               }
             }

      # A sentence taken away is a change too, said as the whole of what it was.
      assert {:ok, gone} =
               Admin.bundle_preview(context.root, "stable", Map.delete(draft, "about"))

      assert gone.changes["about"] == %{"from" => %{summary: "Files issues."}, "to" => nil}
    end

    test "a changed base instruction is a changed field", context do
      document = fn base -> %{"schema" => 1, "instructions" => %{"base" => base}} end
      assert {:ok, _} = Admin.bundle_publish(context.root, "stable", document.("Ours."))

      assert {:ok, preview} = Admin.bundle_preview(context.root, "stable", document.("Theirs."))
      assert preview.changes == %{"instructions.base" => %{"from" => "Ours.", "to" => "Theirs."}}

      assert {:ok, gone} = Admin.bundle_preview(context.root, "stable", %{"schema" => 1})
      assert gone.changes["instructions"] == %{"from" => %{base: "Ours.", override: false}, "to" => nil}
    end

    test "an MCP host is checked against the same policy publishing uses", context do
      Application.put_env(:troupe_plane, :egress_allowed, fn host ->
        host == "mcp.jira.example"
      end)

      on_exit(fn -> Application.delete_env(:troupe_plane, :egress_allowed) end)

      assert {:ok, %{host: "mcp.jira.example", allowed: true}} =
               Admin.mcp_check(context.lead, "https://mcp.jira.example/mcp")

      assert {:ok, %{host: "mcp.other.example", allowed: false}} =
               Admin.mcp_check(context.root, "https://mcp.other.example/mcp")

      assert {:error, error} = Admin.mcp_check(context.root, "not a url")
      assert error.message == "invalid_params"
    end
  end

  describe "a profile as it is written" do
    # The pods follow `spec.configBundleChannel`; bundles, adoption and the servers a
    # profile carries follow the row. A channel set in the editor reached the first only.
    test "its bundle channel is the one in its spec, for the row as for the pods", context do
      beta = %{
        "name" => "beta-dev",
        "image" => "ghcr.io/troupe/worker:1",
        "spec" => %{"configBundleChannel" => "beta"}
      }

      assert {:ok, %{profile: summary}} = Admin.profile_put(context.root, beta)
      assert summary.channel == "beta"
      assert Fleet.get_profile("beta-dev").config_bundle_channel == "beta"
      assert "beta-dev" in Fleet.profiles_on_channel("beta")

      # A spec that names none follows `stable`, which is what the pods are given then.
      assert {:ok, %{profile: summary, changes: changes}} =
               Admin.profile_put(context.root, Map.put(beta, "spec", %{}))

      assert summary.channel == "stable"
      assert changes["config_bundle_channel"] == %{"from" => "beta", "to" => "stable"}

      # And the row's own field is not a second place to say it, which the pods would not
      # hear about.
      assert {:error, error} =
               Admin.profile_put(context.root, Map.put(beta, "config_bundle_channel", "beta"))

      assert error.message == "invalid_params"
      assert error.data.reason =~ "spec.configBundleChannel"
    end

    # Whether a repository's agents and skills may replace the bundle's on the profile's pods
    # (Decision 826): kept in the spec, and refused as anything but true or false, since a
    # pod reads only `true` as on and a "true" saved as text would be on in nobody's eyes
    # but the admin's.
    test "repositoryOverridesBundle is kept when it is a boolean and refused otherwise",
         context do
      profile = %{"name" => "repo-dev", "image" => "ghcr.io/troupe/worker:1"}

      allowed = Map.put(profile, "spec", %{"repositoryOverridesBundle" => true})
      assert {:ok, _} = Admin.profile_put(context.root, allowed)
      assert Fleet.get_profile("repo-dev").spec["repositoryOverridesBundle"] == true

      for value <- ["true", 1, "yes"] do
        sent = Map.put(profile, "spec", %{"repositoryOverridesBundle" => value})
        assert {:error, error} = Admin.profile_put(context.root, sent)
        assert error.message == "invalid_params"
        assert error.data.reason =~ "repositoryOverridesBundle must be true or false"
      end

      assert Fleet.get_profile("repo-dev").spec["repositoryOverridesBundle"] == true
    end

    # Whether a person may offer the profile's pods their own tools (Decision 862): `allow`
    # or `forbid`, and nothing else, since a pod reads only `forbid` as forbidding.
    test "personalTools is kept when it is allow or forbid and refused otherwise", context do
      profile = %{"name" => "tools-dev", "image" => "ghcr.io/troupe/worker:1"}

      for value <- ["forbid", "allow"] do
        sent = Map.put(profile, "spec", %{"personalTools" => value})
        assert {:ok, _} = Admin.profile_put(context.root, sent)
        assert Fleet.get_profile("tools-dev").spec["personalTools"] == value
      end

      for value <- ["Forbid", "deny", true, nil] do
        sent = Map.put(profile, "spec", %{"personalTools" => value})
        assert {:error, error} = Admin.profile_put(context.root, sent)
        assert error.message == "invalid_params"
        assert error.data.reason =~ "personalTools must be allow or forbid"
      end

      assert Fleet.get_profile("tools-dev").spec["personalTools"] == "allow"
    end

    # #1349: whether the agent's file tools refuse a file changed since it was read, a boolean
    # and nothing else, since only `false` turns the check off.
    test "refuseStaleWrites is kept when it is a boolean and refused otherwise", context do
      profile = %{"name" => "writes-dev", "image" => "ghcr.io/troupe/worker:1"}

      for value <- [true, false] do
        sent = Map.put(profile, "spec", %{"refuseStaleWrites" => value})
        assert {:ok, _} = Admin.profile_put(context.root, sent)
        assert Fleet.get_profile("writes-dev").spec["refuseStaleWrites"] == value
      end

      for value <- ["false", 0, nil] do
        sent = Map.put(profile, "spec", %{"refuseStaleWrites" => value})
        assert {:error, error} = Admin.profile_put(context.root, sent)
        assert error.message == "invalid_params"
        assert error.data.reason =~ "refuseStaleWrites must be true or false"
      end

      assert Fleet.get_profile("writes-dev").spec["refuseStaleWrites"] == false
    end

    # Whether the profile's sessions may propose to a team's or the organisation's memory
    # (#965): a boolean and nothing else, since only `false` switches them off and a
    # "false" saved as text would leave them proposing.
    test "memoryProposals is kept when it is a boolean and refused otherwise", context do
      profile = %{"name" => "quiet-dev", "image" => "ghcr.io/troupe/worker:1"}

      for value <- [true, false] do
        assert {:ok, _} = Admin.profile_put(context.root, Map.put(profile, "spec", %{"memoryProposals" => value}))
        assert Fleet.get_profile("quiet-dev").spec["memoryProposals"] == value
      end

      for value <- ["false", 0, "no"] do
        sent = Map.put(profile, "spec", %{"memoryProposals" => value})
        assert {:error, error} = Admin.profile_put(context.root, sent)
        assert error.message == "invalid_params"
        assert error.data.reason =~ "memoryProposals must be true or false"
      end

      assert Fleet.get_profile("quiet-dev").spec["memoryProposals"] == false
    end

    # #1080: the most output one model call on the profile's pods asks for, a number of
    # tokens the pods can read and nothing else.
    test "llm.maxTokens is kept when it is a whole number above 0 and refused otherwise", context do
      llm = %{"endpoint" => "https://llm.example.test/v1"}
      profile = %{"name" => "long-dev", "image" => "ghcr.io/troupe/worker:1"}
      with_cap = &Map.put(profile, "spec", %{"llm" => Map.put(llm, "maxTokens", &1)})

      assert {:ok, _} = Admin.profile_put(context.root, with_cap.(32_000))
      assert Fleet.get_profile("long-dev").spec["llm"]["maxTokens"] == 32_000

      for value <- [0, -1, "16000", 1.5] do
        assert {:error, error} = Admin.profile_put(context.root, with_cap.(value))
        assert error.message == "invalid_params"
        assert error.data.reason =~ "llm.maxTokens must be a whole number of tokens above 0, not"
      end

      assert Fleet.get_profile("long-dev").spec["llm"]["maxTokens"] == 32_000
    end

    test "llm.maxEffort is kept when it is one of the words and refused otherwise", context do
      llm = %{"endpoint" => "https://llm.example.test/v1"}
      profile = %{"name" => "long-dev", "image" => "ghcr.io/troupe/worker:1"}
      with_cap = &Map.put(profile, "spec", %{"llm" => Map.put(llm, "maxEffort", &1)})

      assert {:ok, _} = Admin.profile_put(context.root, with_cap.("medium"))
      assert Fleet.get_profile("long-dev").spec["llm"]["maxEffort"] == "medium"

      for value <- ["enormous", 3] do
        assert {:error, error} = Admin.profile_put(context.root, with_cap.(value))
        assert error.message == "invalid_params"

        assert error.data.reason =~
                 "llm.maxEffort must be one of none, minimal, low, medium, high, xhigh, max"
      end

      assert {:error, error} =
               Admin.profile_put(context.root, Map.put(profile, "spec", %{"llm" => %{"maxEffort" => "low"}}))

      assert error.data.reason =~ "llm.maxEffort"
    end

    # The resource declares it, optional and with no default of its own, so a profile kept
    # in a repository carries it to the plane and no existing resource changes on upgrade.
    test "the WorkerProfile resource declares memoryProposals as an optional boolean" do
      crd =
        "../../../../../charts/troupe/crds/workerprofile.yaml"
        |> Path.expand(__DIR__)
        |> YamlElixir.read_from_file!()

      [%{"schema" => %{"openAPIV3Schema" => schema}}] = crd["spec"]["versions"]
      field = schema["properties"]["spec"]["properties"]["memoryProposals"]

      assert field["type"] == "boolean"
      refute Map.has_key?(field, "default")
    end

    # An identity's subject is optional, so every resource written before it stays valid,
    # and one that is empty or longer than a name is refused by the API server, as
    # `MCPIdentity.problems/1` reports it.
    test "the WorkerProfile resource declares an identity's subject as an optional name" do
      crd =
        "../../../../../charts/troupe/crds/workerprofile.yaml"
        |> Path.expand(__DIR__)
        |> YamlElixir.read_from_file!()

      [%{"schema" => %{"openAPIV3Schema" => schema}}] = crd["spec"]["versions"]
      items = schema["properties"]["spec"]["properties"]["mcpIdentities"]["items"]

      refute "subject" in items["required"]

      assert %{"type" => "string", "minLength" => 1, "maxLength" => 255} =
               items["properties"]["subject"]
    end

    # The custom resource declares the field the plane validates, with the same two words,
    # so a profile written in a repository is refused by the API server where the console
    # would refuse it. Absent is the default, and the resource gives none of its own: no
    # existing resource changes when the chart is upgraded.
    test "the WorkerProfile resource declares personalTools as allow or forbid" do
      crd =
        "../../../../../charts/troupe/crds/workerprofile.yaml"
        |> Path.expand(__DIR__)
        |> YamlElixir.read_from_file!()

      [%{"schema" => %{"openAPIV3Schema" => schema}}] = crd["spec"]["versions"]
      field = schema["properties"]["spec"]["properties"]["personalTools"]

      assert field["type"] == "string"
      assert field["enum"] == ["allow", "forbid"]
      refute Map.has_key?(field, "default")
    end

    test "the WorkerProfile resource declares refuseStaleWrites as a boolean with no default" do
      crd =
        "../../../../../charts/troupe/crds/workerprofile.yaml"
        |> Path.expand(__DIR__)
        |> YamlElixir.read_from_file!()

      [%{"schema" => %{"openAPIV3Schema" => schema}}] = crd["spec"]["versions"]
      field = schema["properties"]["spec"]["properties"]["refuseStaleWrites"]

      assert field["type"] == "boolean"
      refute Map.has_key?(field, "default")
    end

    # Issue #658: a profile's pods may speak to any provider type, the one list the clients
    # offer, and the resource declares the same names, so a profile written in a repository
    # is refused by the API server where the console would refuse it. On the chunk's tip
    # the resource declared anthropic, openai and fake, and refused gemini.
    test "the WorkerProfile resource declares llm.provider as the provider types" do
      crd =
        "../../../../../charts/troupe/crds/workerprofile.yaml"
        |> Path.expand(__DIR__)
        |> YamlElixir.read_from_file!()

      [%{"schema" => %{"openAPIV3Schema" => schema}}] = crd["spec"]["versions"]
      llm = schema["properties"]["spec"]["properties"]["llm"]
      field = llm["properties"]["provider"]

      assert field["enum"] == ProviderTypes.names()
      # No default: one the API server filled in would be a setting nobody wrote, which the
      # rule below would refuse. The operator reads an absent provider as openai.
      refute Map.has_key?(field, "default")
    end

    # The resource refuses an `llm` field without `llm.endpoint` as the plane does, so a
    # profile kept in a repository is refused by the API server where the console would
    # refuse it. On the chunk's tip the resource had no rule, and the operator dropped every
    # such setting without a word. An API server compiles and runs the rule in the cluster
    # job (its dry run of a profile without an endpoint); here it is held to the plane's
    # list of fields, and to a plain message, which the API server requires beside a rule
    # it cannot show as it is.
    test "the WorkerProfile resource refuses llm settings without llm.endpoint, as the plane does" do
      crd =
        "../../../../../charts/troupe/crds/workerprofile.yaml"
        |> Path.expand(__DIR__)
        |> YamlElixir.read_from_file!()

      [%{"schema" => %{"openAPIV3Schema" => schema}}] = crd["spec"]["versions"]
      spec = schema["properties"]["spec"]
      llm = spec["properties"]["llm"]

      # On the spec, since #655 slice 4: a profile that extends another may leave the
      # endpoint to its parent, and the plane checks the profile the two come to.
      assert [%{"rule" => rule, "message" => message}] =
               Enum.filter(spec["x-kubernetes-validations"], &(&1["rule"] =~ "self.llm"))

      refute rule =~ "\n"
      assert rule =~ "(has(self.extends) && self.extends != '') || !has(self.llm) || "
      assert rule =~ "(has(self.llm.endpoint) && self.llm.endpoint != '') || !("

      named = ~r/has\(self\.llm\.(\w+)\)/ |> Regex.scan(rule) |> Enum.map(&List.last/1)
      fields = Enum.sort(Profile.llm_fields())
      assert Enum.sort(Enum.uniq(named) -- ["endpoint"]) == fields
      assert Enum.sort(Map.keys(llm["properties"]) -- ["endpoint"]) == fields

      assert message =~ "llm settings need llm.endpoint"
      assert message =~ "Troupe's built-in model settings"
    end

    test "llm.provider is a provider type, and every llm field needs llm.endpoint", context do
      put = fn llm ->
        Admin.profile_put(context.root, %{
          "name" => "llm-dev",
          "image" => "ghcr.io/troupe/worker:1",
          "spec" => %{"llm" => llm}
        })
      end

      for {provider, endpoint} <- [
            {"gemini", "https://generativelanguage.googleapis.com/v1beta/openai"},
            {"ollama", "http://ollama.models.example.test:11434"},
            {"azure_openai", "https://res.openai.azure.example.test"},
            {"openrouter", "https://openrouter.ai/api/v1"}
          ] do
        llm = %{"provider" => provider, "endpoint" => endpoint}
        assert {:ok, _} = put.(llm)
        assert Fleet.get_profile("llm-dev").spec["llm"] == llm
      end

      # An endpoint alone, or nothing at all, is a profile too.
      assert {:ok, _} = put.(%{"endpoint" => "https://llm-gw.example.test/v1"})
      assert {:ok, _} = put.(%{})

      key = %{"name" => "llm-credentials", "key" => "api-key"}
      prices = %{"m" => %{"input" => 1, "output" => 2}}

      for {llm, words} <- [
            {%{"provider" => "bedrock", "endpoint" => "https://x.example.test"},
             "llm.provider must be one of anthropic, openai, ollama"},
            {%{"provider" => "Gemini", "endpoint" => "https://x.example.test"},
             "llm.provider must be one of"},
            {%{"provider" => "azure_openai"},
             "llm.provider is set without llm.endpoint, and the pods are given the llm settings only with an endpoint"},
            {%{"model" => "gpt-4o"}, "llm.model is set without llm.endpoint"},
            {%{"smallModel" => "mini", "endpoint" => ""},
             "llm.smallModel is set without llm.endpoint"},
            {%{"secretRef" => key}, "llm.secretRef is set without llm.endpoint"},
            {%{"prices" => prices}, "llm.prices is set without llm.endpoint"},
            {%{"provider" => "gemini", "model" => "gemini-2.5-pro", "secretRef" => key},
             "llm.provider, llm.model and llm.secretRef are set without llm.endpoint"}
          ] do
        assert {:error, error} = put.(llm)
        assert error.message == "invalid_params"
        assert error.data.reason =~ words
      end

      # Nothing the refusals named was written.
      assert Fleet.get_profile("llm-dev").spec["llm"] == %{}
    end

    # Who the profile is at a server its bundle calls with client credentials (Decision
    # 747): the owner's to write, and nothing in it secret, so the plane keeps it as it keeps
    # the rest of the spec and says what is missing rather than refusing.
    test "its identities are kept, and what they lack is said", context do
      {:ok, _} =
        Bundles.publish(
          "stable",
          %{
            "schema" => 1,
            "mcp_servers" => [
              %{
                "name" => "jira",
                "url" => "https://mcp.jira.example/mcp",
                "credential_mode" => "client_credentials"
              }
            ]
          },
          announce: false
        )

      incomplete = %{
        "server" => "jira",
        "clientId" => "client-dev",
        "certificateThumbprint" => String.duplicate("A", 43)
      }

      dev = %{
        "name" => "identity-dev",
        "image" => "ghcr.io/troupe/worker:1",
        "spec" => %{"mcpIdentities" => [incomplete]}
      }

      assert {:ok, %{identity_problems: [problem]}} = Admin.profile_put(context.root, dev)
      assert problem =~ "mcp server jira: the identity has no transitKey"

      complete = Map.put(incomplete, "transitKey", "troupe-w-identity-dev.jira")

      assert {:ok, %{identity_problems: []}} =
               Admin.profile_put(context.root, put_in(dev, ["spec", "mcpIdentities"], [complete]))

      assert {:ok, %{spec: spec, identity_problems: []}} =
               Admin.profile_get(context.root, "identity-dev")

      assert spec["mcpIdentities"] == [complete]
    end

    # Its workers are machines somebody registers; a `WorkerProfile` would have the
    # operator run pods for it as well.
    test "one whose workers are machines is not written to the cluster", context do
      FakeWorkerProfiles.start(%{})

      image = "ghcr.io/troupe/worker:1"
      laptops = %{"name" => "laptops", "image" => image, "provisioner" => "ssh"}

      assert {:ok, %{provisioning: provisioning}} = Admin.profile_put(context.root, laptops)
      assert provisioning.state == :not_in_cluster
      refute_received {FakeWorkerProfiles, :applied, "laptops", _resource, _query}

      # A profile on Kubernetes still is, which is what makes the refutation mean something.
      assert {:ok, _} = Admin.profile_put(context.root, %{"name" => "pods", "image" => image})
      assert_received {FakeWorkerProfiles, :applied, "pods", _resource, _query}
    end

    test "its audit row says what an administrator changed", context do
      {:ok, _} =
        Admin.profile_put(context.root, %{
          "name" => "dev",
          "size_class" => "heavy",
          "max_sessions" => 6,
          "warm_workers" => 1,
          "provisioner" => "ssh"
        })

      [event | _] = Audit.list(kind: "profile")
      assert event.action == "profile.put"
      assert event.detail["size_class"] == %{"from" => "standard", "to" => "heavy"}
      assert event.detail["max_sessions"] == %{"from" => nil, "to" => 6}
      assert event.detail["warm_workers"] == %{"from" => 0, "to" => 1}
      assert event.detail["provisioner"] == %{"from" => "kubernetes", "to" => "ssh"}
    end
  end

  # Issue #1497: a profile applied to the cluster directly has no row, and its sessions
  # run on it; the admin readers compose it from its resource as profile.get does.
  describe "a profile the plane has no row for" do
    test "is composed from its resource, saying so and what only a row keeps", context do
      FakeCluster.start()

      :ok =
        FakeCluster.put(
          worker_profile("fixing", %{
            "sessionsPerPod" => 2,
            "permissions" => %{"deny" => ["shell(curl)"]},
            "llm" => %{"endpoint" => "https://models.example.test/v1", "model" => "big"}
          })
        )

      assert Fleet.get_profile("fixing") == nil
      assert {:ok, detail} = Admin.profile_get(context.root, "fixing", true)

      assert detail.source == "resource"
      assert detail.not_kept == ["channel", "room", "budget"]
      assert detail.spec["permissions"] == %{"deny" => ["shell(curl)"]}
      assert detail.spec["llm"]["model"] == "big"
      assert detail.written == %{"extends" => nil, "spec" => detail.spec}
      assert detail.bundle == nil and detail.budget == nil and detail.policy == nil

      summary = detail.profile
      assert summary.name == "fixing" and summary.source == "resource"
      assert summary.replicas == nil and summary.sessions_per_pod == nil
      assert summary.channel == nil and summary.budget_micros == nil
      assert summary.size_class == nil and summary.max_sessions == nil
      assert summary.pods == []

      assert detail.effective.chain == ["fixing"]
      assert detail.effective.bundle == nil
      assert detail.effective.problems == []

      # Read, not recorded.
      assert Fleet.get_profile("fixing") == nil

      # A row's answer says it is one.
      assert {:ok, %{source: "row", not_kept: [], profile: %{source: "row"}}} =
               Admin.profile_get(context.root, "dev")
    end

    test "is listed beside the rows, to a team admin only where their team is granted it",
         context do
      FakeCluster.start()
      :ok = FakeCluster.put(worker_profile("fixing", %{}))
      # A resource the plane has a row for is the row, listed once.
      :ok = FakeCluster.put(worker_profile("dev", %{}))

      assert {:ok, all} = Admin.profiles_list(context.root)
      assert Enum.sort(Enum.map(all, & &1.name)) == ["dev", "fixing", "ux"]
      assert %{source: "resource", replicas: nil, channel: nil} = Enum.find(all, &(&1.name == "fixing"))
      assert %{source: "row"} = Enum.find(all, &(&1.name == "dev"))

      assert {:ok, granted} = Admin.profiles_list(context.lead)
      assert Enum.map(granted, & &1.name) == ["dev"]

      {:ok, _} = Identity.grant(context.engineering, "fixing")
      assert {:ok, granted} = Admin.profiles_list(context.lead)
      assert Enum.sort(Enum.map(granted, & &1.name)) == ["dev", "fixing"]
    end

    test "is unavailable where its resource cannot be read, as profile.get says", context do
      FakeWorkerProfiles.start(%{"fixing" => :exit})

      assert {:error, error} = Admin.profile_get(context.root, "fixing")
      assert error.message == "unavailable"
      assert error.data.failed_reason == "profile_rules_unavailable"
      assert error.data.profile == "fixing"

      # The list still answers with the rows.
      assert {:ok, all} = Admin.profiles_list(context.root)
      assert Enum.sort(Enum.map(all, & &1.name)) == ["dev", "ux"]
    end

    test "is not found where neither a row nor a resource has the name", context do
      FakeCluster.start()

      assert {:error, %{message: "not_found", data: %{profile: "nowhere"}}} =
               Admin.profile_get(context.root, "nowhere")
    end
  end

  describe "a trigger as it is written" do
    setup context do
      {:ok, principal} =
        Admin.principal_create(context.lead, "engineering", %{
          "name" => "bot",
          "profiles" => ["dev"],
          "sponsor" => "lead@example.test"
        })

      definition = %{
        "team" => "engineering",
        "name" => "nightly",
        "principal" => principal.subject,
        "profile" => "dev",
        "source" => %{"kind" => "schedule", "cron" => "0 3 * * 1-5"}
      }

      %{definition: definition}
    end

    # A trigger on a profile the plane has not got fails at every firing, and nothing
    # said so when it was saved. The GitOps pass refused it already.
    test "names a profile the plane has", context do
      assert {:error, error} =
               Admin.trigger_put(context.lead, Map.put(context.definition, "profile", "nowhere"))

      assert error.message == "invalid_params"
      assert error.data.reason =~ "nowhere is not a profile this plane has"
      assert Triggers.get(context.engineering, "nightly") == nil

      assert {:ok, _} = Admin.trigger_put(context.lead, context.definition)

      # Switching it off names no profile and is not asked about one.
      assert {:ok, _} =
               Admin.trigger_put(context.lead, %{
                 "team" => "engineering",
                 "name" => "nightly",
                 "enabled" => false
               })
    end

    test "its audit row says where its outcome goes", context do
      {:ok, _} = Admin.trigger_put(context.lead, context.definition)

      {:ok, _} =
        Admin.trigger_put(context.lead, %{
          "team" => "engineering",
          "name" => "nightly",
          "notify_url" => "https://hooks.example.com/troupe"
        })

      [event | _] = Audit.list(kind: "trigger")
      assert event.action == "trigger.put"

      assert event.detail["notify_url"] == %{
               "from" => nil,
               "to" => "https://hooks.example.com/troupe"
             }
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp worker_profile(name, spec) do
    %{
      "apiVersion" => "troupe.dev/v1alpha1",
      "kind" => "WorkerProfile",
      "metadata" => %{"name" => name, "namespace" => FakeCluster.namespace()},
      "spec" => Map.put(spec, "image", %{"repository" => "ghcr.io/troupe/worker", "tag" => "1"})
    }
  end

  defp session!(id, team, profile) do
    {:ok, session} =
      Sessions.create(%{
        id: id <> "-#{System.unique_integer([:positive])}",
        owner_subject: "someone@example.test",
        team_id: team.id,
        profile: profile,
        state: "active",
        epoch: 1
      })

    session
  end

  # `repository` and `github` are metadata too: the repository a session was created with,
  # and the branch, commit and pull request its pod reported there, never what it wrote.
  # `memory` is whether its last turn read the memory in force, a word and no text; `toolkit`
  # the bundle version and hash that turn ran with, and whether it is the channel's current.
  defp expected_session_keys do
    ~w(activation_error agent archived archived_by epoch erases_at failed_reason github has_prompt id last_active_at last_seq lifespan memory)a ++
      ~w(object_bytes owner pinned)a ++
      ~w(pinned_by pod profile proposals repositories repository rerun_of sensitive state toolkit visibility workspace_bytes)a
  end
end
