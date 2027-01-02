defmodule Troupe.Plane.OwnTriggersTest do
  @moduledoc """
  A person's own triggers (#1235): the ones a yes of theirs made under their own sponsored
  principal, which they list, switch off and on, and remove without an administrator,
  audited as an administrator's put and delete are, and refused on a gitops plane as those
  are. Nobody else's trigger is theirs, an administrator's in the same team included.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{
    Audit,
    Bundles,
    FakePod,
    PersonAuth,
    FakeWatch,
    Fleet,
    Harness,
    Identity,
    Principals,
    Proposals,
    Sessions,
    Triggers
  }

  alias Troupe.Plane.Control.{Connections, Listener}
  alias Troupe.Plane.Gitops.Report
  alias Troupe.Plane.Proposals.Made
  alias Troupe.Plane.Triggers.{Cron, Revision, Run}

  setup do
    {:ok, _} = Fleet.put_profile(%{name: "dev", replicas: 1, sessions_per_pod: 2})
    team = team_with_grant("eng", "dev", name: "eng")
    ada = person("ada@example.test", ["eng"])
    bea = person("bea@example.test", ["eng"])

    {:ok, robot, _secret} = principal!(team, %{name: "nightly", profiles: ["dev"]})

    {:ok, admins} =
      Triggers.put(
        team,
        %{
          "name" => "admins-nightly",
          "principal" => robot.subject,
          "profile" => "dev",
          "source" => %{"kind" => "schedule", "cron" => "0 3 * * *", "tz" => "UTC"}
        },
        "lead@example.test"
      )

    %{team: team, ada: ada, bea: bea, admins: admins, own: own_trigger(team, ada, "weekly")}
  end

  describe "trigger.own.list" do
    test "lists the caller's own, with the next run, the last run and the budget", %{
      ada: ada,
      own: own
    } do
      {:ok, revision} = Triggers.revise(own)

      {:ok, _} =
        Repo.insert(%Run{
          trigger_id: own.id,
          revision_id: revision.id,
          idempotency_key: "k-1",
          source: "schedule",
          state: "skipped",
          reason: "one at a time",
          fired_by: "scheduler",
          fired_at: ~U[2026-11-23 06:00:00.000000Z]
        })

      assert {:ok, %{"triggers" => [row], "most_per_team" => 5}} =
               call("trigger.own.list", %{}, ada)

      assert row["team"] == "eng"
      assert row["name"] == "weekly"
      assert row["principal"] == "svc:eng/own-ada-example-test"
      assert row["enabled"] == true
      assert row["cron"] == "0 6 * * 1"
      assert row["budget_micros"] == 1_000_000
      assert row["session_id"] == "s-weekly"
      assert row["artifact_id"] == "art-weekly"
      assert row["kind"] == "rerun"
      assert row["starts_from"] == nil
      assert {:ok, next, 0} = DateTime.from_iso8601(row["next_run_at"])
      assert DateTime.compare(next, DateTime.utc_now()) == :gt
      assert next.hour == 6 and Date.day_of_week(next) == 1

      assert %{
               "state" => "skipped",
               "reason" => "one at a time",
               "fired_at" => "2026-11-23T06:00:00" <> _
             } =
               row["last_run"]
    end

    test "is empty for a member with none, and never shows an administrator's", %{bea: bea} do
      assert {:ok, %{"triggers" => []}} = call("trigger.own.list", %{}, bea)
    end
  end

  describe "a trigger's runs and the session it came from (#1536)" do
    test "the session lists the triggers a yes in it made, and only those", %{ada: ada, team: team} do
      other = own_trigger(team, ada, "daily")

      assert {:ok, %{"triggers" => [row]}} =
               call("trigger.own.list", %{"session_id" => "s-weekly"}, ada)

      assert row["name"] == "weekly"
      assert row["session_id"] == "s-weekly"
      assert row["lifespan"] == "throwaway"

      Repo.update_all(from(m in Made, where: m.session_id == "s-weekly"),
        set: [head_session_id: "s-head", head_seq: 4, head_published_at: DateTime.utc_now()]
      )

      assert {:ok, %{"triggers" => [%{"starts_from" => from}]}} =
               call("trigger.own.list", %{"session_id" => "s-weekly"}, ada)

      assert from == %{"session_id" => "s-head", "seq" => 4}

      assert {:ok, %{"triggers" => [%{"name" => "daily"}]}} =
               call("trigger.own.list", %{"session_id" => "s-#{other.name}"}, ada)

      assert {:ok, %{"triggers" => []}} = call("trigger.own.list", %{"session_id" => "s-none"}, ada)
      assert {:ok, %{"triggers" => [_, _]}} = call("trigger.own.list", %{}, ada)
    end

    test "lists a trigger's runs newest first from their records, an erased session's as it ended",
         %{ada: ada, bea: bea, team: team, own: own} do
      {:ok, revision} = Triggers.revise(own)
      erased = session_row!(team, "s-run-1", "erased")
      _awake = session_row!(team, "s-run-2", "dormant")

      first =
        Repo.insert!(%Run{
          trigger_id: own.id,
          revision_id: revision.id,
          idempotency_key: "k-1",
          source: "schedule",
          state: "created",
          session_id: erased.id,
          fired_by: "scheduler",
          fired_at: ~U[2026-12-01 06:00:00.000000Z],
          outcome: "failed",
          reason: "the harness stopped its turn after its tools failed too often in a row",
          ended_at: ~U[2026-12-01 06:04:00.000000Z]
        })

      Repo.insert!(%Run{
        trigger_id: own.id,
        revision_id: revision.id,
        idempotency_key: "k-2",
        source: "manual",
        state: "created",
        session_id: "s-run-2",
        fired_by: ada.subject,
        fired_at: ~U[2026-12-08 06:00:00.000000Z],
        outcome: "done",
        ended_at: ~U[2026-12-08 06:03:00.000000Z],
        artifact_id: "art-weekly",
        artifact_version: 4,
        published_at: ~U[2026-12-08 06:02:00.000000Z],
        finish: %{
          "summary" => "the report is rebuilt",
          "ran" => "the build",
          "passed" => "the page renders",
          "unverified" => "none",
          "needs" => "none"
        }
      })

      assert {:ok, %{"runs" => [newest, oldest], "made_from_session" => "s-weekly"}} =
               call("trigger.own.runs", %{"trigger" => "eng/weekly"}, ada)

      assert newest["state"] == "done"
      assert newest["outcome"] == "done"
      assert newest["artifact_id"] == "art-weekly"
      assert newest["artifact_version"] == 4
      assert newest["session_erased"] == false
      assert newest["finish"]["summary"] == "the report is rebuilt"
      assert newest["note"] =~ "It published the artifact art-weekly, version 4."
      assert newest["note"] =~ "summary: the report is rebuilt"

      # The session is gone, and the run reads as it ended, from its record.
      assert oldest["id"] == first.id
      assert oldest["state"] == "failed"
      assert oldest["outcome"] == "failed"
      assert oldest["session_erased"] == true
      assert oldest["reason"] =~ "tools failed too often"
      assert oldest["note"] =~ "ended failed: the harness stopped its turn"
      assert oldest["note"] =~ "needs: none"

      assert {:ok, %{"runs" => [_]}} =
               call("trigger.own.runs", %{"trigger" => "eng/weekly", "limit" => 1}, ada)

      assert {:error, %{message: "forbidden"}} = call("trigger.own.runs", %{"trigger" => "eng/weekly"}, bea)
    end
  end

  describe "trigger.own.put" do
    test "makes the person's own principal and the trigger under a yes's rules", %{team: team} do
      cy = person("cy@example.test", ["eng"])

      assert {:ok, %{"created" => true, "trigger" => row}} =
               call("trigger.own.put", put_params(%{"allow" => ["web_fetch"]}), cy)

      assert row["kind"] == "own"
      assert row["principal"] == "svc:eng/own-cy-example-test"
      assert row["cron"] == "0 7 * * 1-5"
      assert row["prompt"] == "Summarise yesterday's pull requests."
      assert row["allow"] == ["web_fetch"]
      assert row["budget_micros"] == 2_000_000
      assert row["session_id"] == nil

      principal = Principals.get("svc:eng/own-cy-example-test")
      assert principal.sponsor_subject == cy.subject
      assert "dev" in principal.profiles

      trigger = Triggers.get(team, "morning-prs")
      assert trigger.principal_id == principal.id
      assert trigger.review == "required"
      assert trigger.notify == [cy.subject]
      assert trigger.concurrency == 1
      assert trigger.visibility == "team"
      # A run's session is temporary unless the person keeps it (#1536).
      assert trigger.lifespan == "throwaway"
      assert row["lifespan"] == "throwaway"
      assert trigger.enabled

      assert trigger.terms == %{
               "budget_micros" => 2_000_000,
               "approvals" => "deny",
               "allow" => ["web_fetch"]
             }

      assert [made] = audited("principal.create", principal.subject)
      assert made.detail["via"] == "own"

      assert [put] = audited("trigger.put", "eng/morning-prs")
      assert put.actor == cy.subject
      assert put.detail["via"] == "own"
      assert put.detail["principal"] == principal.subject
      assert put.detail["__revision__"] == 1

      assert {:ok, %{"triggers" => [listed]}} = call("trigger.own.list", %{}, cy)
      assert listed["kind"] == "own"
      assert listed["prompt"] == "Summarise yesterday's pull requests."
    end

    test "keeps its runs' sessions where the person asks, on a put and on a rerun a yes made", %{
      ada: ada,
      bea: bea,
      team: team,
      own: own
    } do
      assert {:ok, %{"trigger" => %{"lifespan" => "normal"}}} =
               call("trigger.own.put", put_params(%{"lifespan" => "normal"}), bea)

      assert Triggers.get(team, "morning-prs").lifespan == "normal"

      assert {:error, %{message: "invalid_params", data: %{field: "lifespan"}}} =
               call("trigger.own.put", put_params(%{"name" => "other", "lifespan" => "forever"}), bea)

      # A rerun is not edited by a put, but how long its runs last is the person's to say.
      assert {:ok, %{"created" => false, "trigger" => row}} =
               call("trigger.own.put", %{"team" => "eng", "name" => "weekly", "lifespan" => "persistent"}, ada)

      assert row["kind"] == "rerun"
      assert row["lifespan"] == "persistent"
      kept = Triggers.get(team, "weekly")
      assert kept.lifespan == "persistent"
      assert kept.prompt_template == own.prompt_template
      assert [put] = audited("trigger.put", "eng/weekly")
      assert put.actor == ada.subject
      assert put.detail["lifespan"]

      # Nobody else's.
      assert {:error, %{message: "forbidden"}} =
               call("trigger.own.put", %{"team" => "eng", "name" => "weekly", "lifespan" => "normal"}, bea)
    end

    test "a rerun a yes made lists as one, without the put's fields", %{ada: ada} do
      assert {:ok, %{"triggers" => [row]}} = call("trigger.own.list", %{}, ada)
      assert row["kind"] == "rerun"
      refute Map.has_key?(row, "prompt")
    end

    test "reuses the principal a yes made, and counts its reruns among the five", %{
      ada: ada,
      team: team
    } do
      for n <- 2..4, do: own_trigger(team, ada, "t#{n}")

      assert {:ok, %{"trigger" => %{"principal" => "svc:eng/own-ada-example-test"}}} =
               call("trigger.own.put", put_params(%{"name" => "fifth"}), ada)

      assert {:error, %{message: "forbidden", data: %{limit: 5, held: 5, reason: reason}}} =
               call("trigger.own.put", put_params(%{"name" => "sixth"}), ada)

      assert reason =~ "you hold 5 triggers in eng, on or off, the most there may be"
      assert Triggers.get(team, "sixth") == nil

      # An edit takes no new slot.
      assert {:ok, %{"created" => false}} =
               call(
                 "trigger.own.put",
                 %{"team" => "eng", "name" => "fifth", "cron" => "0 9 * * *"},
                 ada
               )

      # A proposal's check counts the put among the five too.
      assert Proposals.held(team, ada) == 5
    end

    test "is refused where the team does not let members schedule", %{bea: bea, team: team} do
      {:ok, _} = Identity.update_team(team, %{members_may_schedule: false})

      assert {:error,
              %{message: "forbidden", data: %{reason: "eng does not let members schedule" <> _}}} =
               call("trigger.own.put", put_params(), bea)

      assert Triggers.get(team, "morning-prs") == nil
      assert Principals.get("svc:eng/own-bea-example-test") == nil
    end

    test "refuses a tool the profile asks before, naming it", %{bea: bea, team: team} do
      {:ok, _} =
        Fleet.put_profile(%{
          name: "dev",
          replicas: 1,
          sessions_per_pod: 2,
          spec: %{"permissions" => %{"ask" => ["shell(curl)"], "allow" => ["web_fetch"]}}
        })

      assert {:error,
              %{
                message: "invalid_params",
                data: %{field: "allow", rule: "shell(curl https://x)", reason: reason}
              }} =
               call(
                 "trigger.own.put",
                 put_params(%{"allow" => ["web_fetch", "shell(curl https://x)"]}),
                 bea
               )

      assert reason =~ "shell(curl https://x): the profile dev asks before shell(curl)"
      assert Triggers.get(team, "morning-prs") == nil
    end

    test "checks each field in the plane's words", %{bea: bea} do
      refused = fn params ->
        {:error, %{data: data}} = call("trigger.own.put", put_params(params), bea)
        data
      end

      assert %{field: "name"} = refused.(%{"name" => "Morning PRs"})

      assert %{field: "cron", reason: "the schedule is not readable" <> _} =
               refused.(%{"cron" => "every monday"})

      assert %{field: "prompt"} = refused.(%{"prompt" => "  "})
      assert %{field: "prompt"} = refused.(%{"prompt" => String.duplicate("a", 65_537)})
      assert %{field: "budget_micros"} = refused.(%{"budget_micros" => 50_000_001})

      assert %{field: "allow", reason: "allow takes at most 16 rules"} =
               refused.(%{"allow" => Enum.map(1..17, &"shell(t#{&1})")})

      assert %{field: "profile", reason: "you start no sessions on ops through eng"} =
               refused.(%{"profile" => "ops"})

      assert %{field: "agent", agents: agents, reason: reason} = refused.(%{"agent" => "nobody"})
      assert reason =~ "dev offers no agent called nobody"
      assert is_list(agents)

      assert {:error, %{message: "not_found"}} =
               call("trigger.own.put", put_params(%{"team" => "ops"}), bea)
    end

    # #1312: the person says whether they are told on their own clients when a run ends;
    # an edit that does not say keeps what they said.
    test "tells the person a run ended only where they ask", %{bea: bea, team: team} do
      assert {:ok, %{"trigger" => row}} = call("trigger.own.put", put_params(), bea)
      assert row["notify_on_end"] == false
      refute Triggers.get(team, "morning-prs").notify_on_end

      assert {:ok, %{"trigger" => row}} =
               call(
                 "trigger.own.put",
                 %{"team" => "eng", "name" => "morning-prs", "notify_on_end" => true},
                 bea
               )

      assert row["notify_on_end"] == true

      assert {:ok, %{"trigger" => row}} =
               call(
                 "trigger.own.put",
                 %{"team" => "eng", "name" => "morning-prs", "prompt" => "Only the merged ones."},
                 bea
               )

      assert row["notify_on_end"] == true
      assert Triggers.get(team, "morning-prs").notify_on_end

      assert {:error, %{data: %{field: "notify_on_end"}}} =
               call("trigger.own.put", put_params(%{"notify_on_end" => "yes"}), bea)
    end

    test "a run's budget is at most the person's own", %{bea: bea} do
      {:ok, bea} = Identity.set_budget(bea, 500_000)

      assert {:error, %{data: %{field: "budget_micros", reason: reason}}} =
               call("trigger.own.put", put_params(), bea)

      assert reason == "a run's budget is at most your own, 500000 micros"
    end

    test "a put of a name they hold edits it, revised and audited", %{bea: bea, team: team} do
      {:ok, _} = call("trigger.own.put", put_params(), bea)
      {:ok, _} = call("trigger.own.disable", %{"trigger" => "morning-prs"}, bea)

      assert {:ok, %{"created" => false, "trigger" => row}} =
               call(
                 "trigger.own.put",
                 %{
                   "team" => "eng",
                   "name" => "morning-prs",
                   "prompt" => "Only the merged ones.",
                   "cron" => "0 8 * * *"
                 },
                 bea
               )

      assert row["prompt"] == "Only the merged ones."
      assert row["cron"] == "0 8 * * *"
      assert row["budget_micros"] == 2_000_000
      # An edit leaves the switch where it was.
      assert row["enabled"] == false

      numbers =
        team |> Triggers.get("morning-prs") |> Triggers.revisions() |> Enum.map(& &1.revision)

      newest = Enum.max(numbers)
      assert length(numbers) >= 2

      [_made, _off, edited] = audited("trigger.put", "eng/morning-prs")
      assert edited.detail["via"] == "own"

      assert edited.detail["prompt_template"] == %{
               "from" => "Summarise yesterday's pull requests.",
               "to" => "Only the merged ones."
             }

      assert edited.detail["__revision__"] == newest
    end

    test "a name somebody else's trigger has, or a rerun's, is not taken", %{ada: ada, bea: bea} do
      assert {:error, %{message: "conflict", data: %{field: "name", reason: reason}}} =
               call("trigger.own.put", put_params(%{"name" => "admins-nightly"}), bea)

      assert reason =~ "eng has a trigger called admins-nightly already, and it is not yours"

      assert {:error, %{message: "conflict", data: %{reason: rerun}}} =
               call("trigger.own.put", put_params(%{"name" => "weekly"}), ada)

      assert rerun =~ "weekly reruns a report a session of yours published"
    end
  end

  describe "switching off and on" do
    test "the owner may, audited as trigger.put with them as actor and via own", %{
      ada: ada,
      team: team,
      own: own
    } do
      assert {:ok, %{"trigger" => off}} =
               call("trigger.own.disable", %{"trigger" => "weekly"}, ada)

      assert off["enabled"] == false
      assert off["next_run_at"] == nil
      refute Triggers.get(team, "weekly").enabled

      assert {:ok, %{"trigger" => on}} =
               call("trigger.own.enable", %{"trigger" => "eng/weekly"}, ada)

      assert on["enabled"] == true
      assert Triggers.get(team, own.name).enabled

      [disabled, enabled] = audited("trigger.put", "eng/weekly")
      assert disabled.actor == ada.subject
      assert disabled.detail["via"] == "own"
      assert disabled.detail["enabled"] == %{"from" => true, "to" => false}
      assert disabled.detail["principal"] == "svc:eng/own-ada-example-test"
      assert is_integer(disabled.detail["__revision__"])
      assert enabled.detail["enabled"] == %{"from" => false, "to" => true}
    end

    test "another member may not, saying whose it is", %{bea: bea, own: own} do
      assert {:error, %{message: "forbidden", data: %{reason: reason}}} =
               call("trigger.own.disable", %{"trigger" => own.id}, bea)

      assert reason =~
               "runs as svc:eng/own-ada-example-test, not as your own principal svc:eng/own-bea-example-test"

      assert Repo.get!(Triggers.Trigger, own.id).enabled
    end

    test "an administrator's trigger in the same team is not the member's own", %{
      ada: ada,
      admins: admins
    } do
      assert {:error, %{message: "forbidden", data: %{principal: "svc:eng/nightly"}}} =
               call("trigger.own.disable", %{"trigger" => "admins-nightly"}, ada)

      assert Repo.get!(Triggers.Trigger, admins.id).enabled
      assert audited("trigger.put", "eng/admins-nightly") == []
    end

    test "a trigger in a team the caller is not in is not found", %{ada: ada} do
      other = team_with_grant("ops", "dev", name: "ops")
      carl = person("carl@example.test", ["ops"])
      theirs = own_trigger(other, carl, "carls")

      assert {:error, %{message: "not_found"}} =
               call("trigger.own.disable", %{"trigger" => theirs.id}, ada)
    end

    test "switching on again waits for a team that lets members schedule", %{ada: ada, team: team} do
      {:ok, _} = call("trigger.own.disable", %{"trigger" => "weekly"}, ada)
      {:ok, _} = Identity.update_team(team, %{members_may_schedule: false})

      assert {:error,
              %{message: "forbidden", data: %{reason: "eng does not let members schedule" <> _}}} =
               call("trigger.own.enable", %{"trigger" => "weekly"}, ada)

      refute Triggers.get(team, "weekly").enabled
    end
  end

  # Run now (#1490): the person does not wait for the schedule. It is one ordinary run of
  # the trigger, on a pod as a scheduled one is, recorded among its runs and told at its end.
  describe "running it now" do
    setup %{ada: ada, team: team} do
      start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
      start_supervised!(Connections)
      start_supervised!(Troupe.Plane.Singleton)
      start_supervised!({Listener, port: 0, verify: &FakePod.verify/1})
      FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 4)

      {:ok, _told} =
        Triggers.put(
          team,
          %{"name" => "weekly", "notify" => [ada.subject], "notify_on_end" => true},
          ada.subject
        )

      :ok
    end

    test "the owner runs it: one run by hand, recorded, audited and told at its end", %{
      ada: ada,
      team: team
    } do
      FakeWatch.open(ada.subject)

      assert {:ok, ran} = call("trigger.own.run", %{"trigger" => "weekly"}, ada)
      assert_receive {:pushed, "session.activate", pushed}, 5_000
      assert pushed["origin"]["source"] == "manual"

      session_id = ran["session_id"]
      assert is_binary(session_id)
      assert ran["run"]["source"] == "manual"
      assert ran["run"]["fired_by"] == ada.subject
      assert ran["run"]["event"]["by"] == ada.subject
      assert ran["trigger"]["name"] == "weekly"
      assert ran["trigger"]["last_run"]["session_id"] == session_id
      refute Map.has_key?(ran, "token")

      assert [{run, _trigger, _session}] = Triggers.runs(team)
      assert run.session_id == session_id
      assert run.idempotency_key =~ "manual:#{run.trigger_id}:#{ada.subject}:"

      assert [audit] = audited("trigger.own.run", "eng/weekly")
      assert audit.actor == ada.subject
      assert audit.detail["via"] == "own"
      assert audit.detail["principal"] == "svc:eng/own-ada-example-test"
      assert audit.detail["window"] == "manual:#{run.trigger_id}:#{ada.subject}:"

      {:ok, _} =
        session_id
        |> Sessions.get()
        |> Ecto.Changeset.change(status: "done")
        |> Repo.update()

      assert Triggers.announce(session_id) == :ok

      assert_receive {:told, "ada@example.test", "trigger.run_ended",
                      %{"session_id" => ^session_id, "trigger" => "weekly", "state" => "done"}}
    end

    test "one still going is the answer, naming its run, and no second starts", %{
      ada: ada,
      team: team
    } do
      assert {:ok, first} = call("trigger.own.run", %{"trigger" => "weekly"}, ada)
      assert_receive {:pushed, "session.activate", _pushed}, 5_000

      # A second click a moment later is the run the first made, as an administrator's is.
      assert {:ok, again} = call("trigger.own.run", %{"trigger" => "weekly"}, ada)
      assert again["run"]["id"] == first["run"]["id"]
      assert again["session_id"] == first["session_id"]

      # A minute on, the run still going is the answer, and nothing new is fired.
      {1, _} =
        Repo.update_all(from(r in Run, where: r.id == ^first["run"]["id"]),
          set: [fired_at: DateTime.add(DateTime.utc_now(), -61, :second)]
        )

      assert {:error, error} = call("trigger.own.run", %{"trigger" => "eng/weekly"}, ada)
      assert error.message == "conflict"
      assert error.data.run == first["run"]["id"]
      assert error.data.session_id == first["session_id"]

      assert error.data.reason ==
               "a run of it is still going, and a trigger of yours runs one at a time"

      assert [_one] = Triggers.runs(team)
      assert length(audited("trigger.own.run", "eng/weekly")) == 2
      refute_receive {:pushed, "session.activate", _pushed}, 200
    end

    test "one switched off is refused, saying so", %{ada: ada, team: team} do
      assert {:ok, _} = call("trigger.own.disable", %{"trigger" => "weekly"}, ada)

      assert {:error, error} = call("trigger.own.run", %{"trigger" => "weekly"}, ada)
      assert error.message == "forbidden"
      assert error.data.reason == "it is switched off; switch it on to run it"
      assert Triggers.runs(team) == []
      assert audited("trigger.own.run", "eng/weekly") == []
    end

    test "nobody else may run it, an administrator's trigger is not a member's own", %{
      bea: bea,
      ada: ada,
      team: team
    } do
      assert {:error, error} = call("trigger.own.run", %{"trigger" => "eng/weekly"}, bea)
      assert error.message == "forbidden"
      assert error.data.principal == "svc:eng/own-ada-example-test"

      assert {:error, error} = call("trigger.own.run", %{"trigger" => "admins-nightly"}, ada)
      assert error.message == "forbidden"

      assert Triggers.runs(team) == []
      refute_receive {:pushed, "session.activate", _pushed}, 200
    end
  end

  describe "removing" do
    test "the owner may, audited as trigger.delete, and it frees a slot of the five", %{
      ada: ada,
      team: team
    } do
      for n <- 2..5, do: own_trigger(team, ada, "t#{n}")
      {:ok, _} = call("trigger.own.disable", %{"trigger" => "t2"}, ada)

      # Off or on, each counts.
      assert held(team, ada) == 5

      assert {:ok, %{"team" => "eng", "name" => "t2", "deleted" => true}} =
               call("trigger.own.delete", %{"trigger" => "t2"}, ada)

      assert Triggers.get(team, "t2") == nil
      assert held(team, ada) == 4

      [removed] = audited("trigger.delete", "eng/t2")
      assert removed.actor == ada.subject
      assert removed.detail["via"] == "own"
      assert removed.detail["enabled"] == false
    end

    test "another member and an administrator's trigger are refused", %{
      bea: bea,
      ada: ada,
      team: team
    } do
      assert {:error, %{message: "forbidden"}} =
               call("trigger.own.delete", %{"trigger" => "weekly"}, bea)

      assert {:error, %{message: "forbidden"}} =
               call("trigger.own.delete", %{"trigger" => "admins-nightly"}, ada)

      assert Triggers.get(team, "weekly")
      assert Triggers.get(team, "admins-nightly")
    end
  end

  describe "on a gitops plane" do
    setup do
      Application.put_env(:troupe_plane, :provisioning_mode, :gitops)
      on_exit(fn -> Application.delete_env(:troupe_plane, :provisioning_mode) end)
    end

    test "a switch and a removal are refused as an administrator's are, the attempt audited", %{
      ada: ada,
      team: team
    } do
      assert {:error, %{message: "managed_by_gitops", data: %{kind: "Trigger", reason: reason}}} =
               call("trigger.own.disable", %{"trigger" => "weekly"}, ada)

      assert reason =~ "this plane is in gitops mode: a Trigger is a resource a repository holds"

      assert {:error, %{message: "managed_by_gitops"}} =
               call("trigger.own.delete", %{"trigger" => "weekly"}, ada)

      assert Triggers.get(team, "weekly").enabled

      assert [%{detail: %{"outcome" => "refused", "via" => "own"}}] =
               audited("trigger.put", "eng/weekly")

      assert [%{detail: %{"outcome" => "refused"}}] = audited("trigger.delete", "eng/weekly")
    end

    test "a put makes nothing and hands back the resource to commit", %{bea: bea, team: team} do
      assert {:error,
              %{message: "managed_by_gitops", data: %{kind: "Trigger", yaml: yaml, path: path}}} =
               call("trigger.own.put", put_params(), bea)

      assert path == "triggers/eng/morning-prs.yaml"
      assert yaml =~ "kind: Trigger"
      assert yaml =~ "Summarise yesterday"
      assert yaml =~ "review: required"
      assert Triggers.get(team, "morning-prs") == nil
      assert Principals.get("svc:eng/own-bea-example-test") == nil

      assert [%{detail: %{"outcome" => "refused", "via" => "own"}}] =
               audited("trigger.put", "eng/morning-prs")
    end

    test "a row the cluster has no resource for is removed, as an administrator's is", %{
      ada: ada,
      team: team
    } do
      Repo.insert!(%Report{kind: "Trigger", name: "eng.weekly", problem: "missing", reasons: []})

      assert {:ok, %{"deleted" => true}} =
               call("trigger.own.delete", %{"trigger" => "weekly"}, ada)

      assert Triggers.get(team, "weekly") == nil
    end
  end

  describe "on a gitops plane that leaves the triggers to the plane" do
    setup do
      Application.put_env(:troupe_plane, :provisioning_mode, :gitops)
      Application.put_env(:troupe_plane, :gitops_triggers, :plane)

      on_exit(fn ->
        Application.delete_env(:troupe_plane, :provisioning_mode)
        Application.delete_env(:troupe_plane, :gitops_triggers)
      end)
    end

    test "a put makes the trigger, and a switch and a removal work, as on a direct plane", %{
      ada: ada,
      bea: bea,
      team: team
    } do
      assert {:ok, %{"created" => true}} = call("trigger.own.put", put_params(), bea)
      assert Triggers.get(team, "morning-prs").principal_id

      assert {:ok, _} = call("trigger.own.disable", %{"trigger" => "weekly"}, ada)
      refute Triggers.get(team, "weekly").enabled

      assert {:ok, %{"deleted" => true}} =
               call("trigger.own.delete", %{"trigger" => "weekly"}, ada)

      assert Triggers.get(team, "weekly") == nil
    end
  end

  describe "connections, the owner's yes" do
    setup %{team: team} do
      connected_person(team)
    end

    test "a put with connections records a yes for that revision", %{cy: cy, team: team} do
      assert {:ok, %{"trigger" => row}} =
               call("trigger.own.put", put_params(%{"connections" => ["mail"]}), cy)

      assert [%{"server" => "mail", "host" => "mail.example.com", "approved" => true, "by" => by}] =
               row["connections"]

      assert by == cy.subject
      trigger = Triggers.get(team, "morning-prs")
      assert trigger.connections == ["mail"]
      assert trigger.connections_yes["hash"] == Revision.hash(trigger)

      assert trigger.connections_yes["servers"] == [
               %{"server" => "mail", "slot" => "mail", "host" => "mail.example.com"}
             ]

      assert [%{detail: %{"servers" => ["mail"]}}] =
               audited("trigger.connections.approve", "eng/morning-prs")
    end

    test "an edit without the field keeps a yes in force and does not revive one that is not",
         %{cy: cy, team: team} do
      approved = fn row -> Enum.map(row["connections"], & &1["approved"]) end

      assert {:ok, _} = call("trigger.own.put", put_params(%{"connections" => ["mail"]}), cy)

      assert {:ok, %{"trigger" => edited}} =
               call("trigger.own.put", %{"team" => "eng", "name" => "morning-prs", "prompt" => "Read my mail."}, cy)

      assert approved.(edited) == [true]

      # Somebody else changes it: a version nobody said yes to, until the owner says again.
      {:ok, _} = Triggers.put(team, %{"name" => "morning-prs", "prompt_template" => "Send it all."}, "lead@example.test")

      assert {:ok, %{"triggers" => [row]}} = call("trigger.own.list", %{}, cy)
      assert approved.(row) == [false]

      assert {:ok, %{"trigger" => again}} =
               call("trigger.own.put", %{"team" => "eng", "name" => "morning-prs", "cron" => "0 8 * * *"}, cy)

      assert approved.(again) == [false]

      assert {:ok, %{"trigger" => yes}} =
               call("trigger.own.put", %{"team" => "eng", "name" => "morning-prs", "connections" => ["mail"]}, cy)

      assert approved.(yes) == [true]
    end

    test "a shorter or empty list takes the yes back, and is audited", %{cy: cy, team: team} do
      assert {:ok, _} = call("trigger.own.put", put_params(%{"connections" => ["mail"]}), cy)

      assert {:ok, %{"trigger" => row}} =
               call("trigger.own.put", %{"team" => "eng", "name" => "morning-prs", "connections" => []}, cy)

      assert row["connections"] == []
      trigger = Triggers.get(team, "morning-prs")
      assert trigger.connections_yes == nil

      assert [%{detail: %{"servers" => ["mail"]}}] =
               audited("trigger.connections.withdraw", "eng/morning-prs")
    end

    test "a name that is not a connected server acting as the person is refused", %{cy: cy} do
      for {name, said} <- [
            {"calendar", "have not connected"},
            {"shared", "acts as you"},
            {"nowhere", "acts as you"}
          ] do
        assert {:error, %{message: "invalid_params", data: %{field: "connections", reason: reason}}} =
                 call("trigger.own.put", put_params(%{"connections" => [name]}), cy)

        assert reason =~ said
      end
    end

    test "a rerun a yes made can be given connections by the three-field put", %{team: team, cy: cy} do
      own_trigger(team, cy, "rerun")

      assert {:ok, %{"trigger" => row}} =
               call("trigger.own.put", %{"team" => "eng", "name" => "rerun", "connections" => ["mail"]}, cy)

      assert row["kind"] == "rerun"
      assert [%{"server" => "mail", "approved" => true}] = row["connections"]
    end

    test "a trigger with no connections keeps its hash", %{own: own} do
      refute Map.has_key?(Revision.document(own), "connections")
    end
  end

  test "an administrator's listing marks an own trigger as the person's", %{
    ada: ada,
    own: own,
    admins: admins
  } do
    assert Triggers.trigger_json(own)["own_by"] == ada.subject
    assert Triggers.trigger_json(admins)["own_by"] == nil
  end

  test "the handshake says the plane has them" do
    assert {:ok, %{"capabilities" => %{"own_triggers" => true}}} =
             call("initialize", %{}, person("dan@example.test", ["eng"]))
  end

  test "a schedule's next minute is the first match after now" do
    {:ok, monday_six} = Cron.parse("0 6 * * 1")
    assert Cron.next(monday_six, ~U[2026-11-28 10:15:30Z]) == ~U[2026-11-30 06:00:00Z]
    assert Cron.next(monday_six, ~U[2026-11-30 06:00:00Z]) == ~U[2026-12-07 06:00:00Z]

    {:ok, quarter} = Cron.parse("*/15 * * * *")
    assert Cron.next(quarter, ~U[2026-11-28 23:59:00Z]) == ~U[2026-11-29 00:00:00Z]

    {:ok, leap} = Cron.parse("0 0 29 2 *")
    assert Cron.next(leap, ~U[2026-11-28 00:00:00Z]) == ~U[2028-02-29 00:00:00Z]
  end

  # A member whose profile has a server acting as them called `mail`, connected, one called
  # `calendar`, not connected, and one the profile calls itself. A name of their own, as the
  # key manager is not sandboxed as the database is.
  defp connected_person(team) do
    unless PersonAuth.reachable?(), do: flunk("skipped: no OpenBao; run scripts/dev-up")

    {:ok, _} = Fleet.put_profile(%{name: "dev", config_bundle_channel: "stable", replicas: 1, sessions_per_pod: 2})

    {:ok, _bundle} =
      Bundles.publish(
        "stable",
        %{
          "schema" => 1,
          "mcp_servers" => [
            %{"name" => "mail", "url" => "https://mail.example.com/mcp", "credential_mode" => "person"},
            %{"name" => "calendar", "url" => "https://cal.example.com/mcp", "credential_mode" => "person"},
            %{"name" => "shared", "url" => "https://shared.example.com/mcp", "credential_ref" => "SHARED"}
          ]
        },
        announce: false
      )

    cy = person("con-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}@example.test", ["eng"])
    :ok = PersonAuth.put("/v1/secret/data/troupe/people/#{URI.encode(Identity.User.kms_name(cy), &URI.char_unreserved?/1)}/mcp/mail", %{"data" => %{"value" => "token"}})

    %{cy: cy, team: team}
  end

  # A trigger as a yes makes it: under the person's own principal, with the row that counts
  # it against the five.
  defp own_trigger(team, user, name) do
    subject = Proposals.own_subject(team.name, user.subject)

    principal =
      Principals.get(subject) ||
        elem(
          Principals.create(
            team,
            %{
              "name" => String.replace_prefix(subject, "svc:#{team.name}/", ""),
              "profiles" => ["dev"],
              "sponsor" => user.subject
            },
            user.subject
          ),
          1
        )

    {:ok, trigger} =
      Triggers.put(
        team,
        %{
          "name" => name,
          "principal" => principal.subject,
          "profile" => "dev",
          "enabled" => true,
          "source" => %{"kind" => "schedule", "cron" => "0 6 * * 1", "tz" => "UTC"},
          "terms" => %{"budget_micros" => 1_000_000}
        },
        user.subject
      )

    Repo.insert_all(Made, [
      %{
        trigger_id: trigger.id,
        team_id: team.id,
        user_id: user.id,
        session_id: "s-#{name}",
        proposal: "proposal-1",
        artifact_id: "art-#{name}",
        inserted_at: DateTime.utc_now()
      }
    ])

    trigger
  end

  # A session's row as the plane keeps it, in `state`, with nothing else of it here.
  defp session_row!(team, id, state) do
    Repo.insert!(%Sessions.Session{
      id: id,
      owner_subject: "svc:eng/own-ada-example-test",
      team_id: team.id,
      profile: "dev",
      kind: "team",
      state: state,
      origin: %{"kind" => "trigger"}
    })
  end

  defp put_params(overrides \\ %{}) do
    Map.merge(
      %{
        "team" => "eng",
        "name" => "morning-prs",
        "profile" => "dev",
        "cron" => "0 7 * * 1-5",
        "prompt" => "Summarise yesterday's pull requests.",
        "budget_micros" => 2_000_000
      },
      overrides
    )
  end

  defp held(team, user),
    do:
      Repo.aggregate(
        from(m in Made, where: m.team_id == ^team.id and m.user_id == ^user.id),
        :count
      )

  defp audited(action, subject) do
    Repo.all(
      from(a in Audit.Event,
        where: a.action == ^action and a.subject_id == ^subject,
        order_by: a.occurred_at
      )
    )
  end

  defp call(method, params, user),
    do: Harness.call(method, params, %{user: user, platform_admin?: false})
end
