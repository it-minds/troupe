defmodule Troupe.Plane.RerunChainTest do
  @moduledoc """
  A rerun's runs form a chain (#1623): the first starts on the files of the session the yes
  was said in, each later one on those of the last run that published, as they were when it
  went to sleep, and a run that published nothing moves nothing.
  """

  use Troupe.Plane.DataCase, async: false

  import Troupe.Eventually

  alias Troupe.Plane.Control.{Connections, Listener}
  alias Troupe.Plane.{FakePod, Fleet, Harness, Repo, Sessions, Triggers}
  alias Troupe.Plane.Proposals.Made
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Triggers.{Chain, Run}
  alias Troupe.Protocol.SessionId

  @moduletag timeout: 60_000
  @draft %{
    "name" => "rerun-weekly-numbers",
    "schedule" => "every week",
    "source" => %{"kind" => "schedule", "cron" => "0 6 * * 1", "tz" => "UTC"},
    "prompt_template" => "Make the report again.",
    "starts_from" => "session",
    "terms" => %{"budget_micros" => 1_000_000, "approvals" => "deny", "allow" => []}
  }

  setup do
    start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
    start_supervised!(Connections)
    start_supervised!(Troupe.Plane.Singleton)
    start_supervised!({Listener, port: 0, verify: &FakePod.verify/1})

    {:ok, _} = Fleet.put_profile(%{name: "dev", replicas: 1, sessions_per_pod: 10})
    team = team_with_grant("eng", "dev", name: "eng", budget_micros: 0)
    ada = person("ada@example.test", ["eng"])

    delete_artifact_objects_on_exit()

    {:ok, artifact} =
      Harness.call(
        "artifact.publish",
        %{
          "title" => "Weekly numbers",
          "kind" => "html",
          "visibility" => "private",
          "files" => [
            %{
              "path" => "index.html",
              "content_type" => "text/html",
              "bytes" => Base.encode64("<h1>1</h1>")
            }
          ]
        },
        %{user: ada, platform_admin?: false}
      )

    proposal = %{
      "id" => "proposal-1",
      "kind" => "trigger",
      "key" => "artifact:" <> artifact["id"],
      "draft" => Map.put(@draft, "artifact", %{"id" => artifact["id"], "title" => "Weekly numbers"})
    }

    pod =
      FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0",
        capacity: 10,
        answers: %{
          "session.proposal.get" => %{"proposal" => proposal, "workspace_seq" => 7}
        }
      )

    %{team: team, ada: ada, pod: pod, source: running(ada, team, pod)}
  end

  test "the first run starts from the session the yes was said in", c do
    trigger = rerun(c)
    assert Chain.head(trigger) == {c.source.id, 7}

    run = fire(trigger, c)
    assert_receive {:pushed, "session.activate", %{"fork" => fork}}, 5_000

    assert %{"parent" => parent, "seq" => 7, "reason" => "rerun"} = fork
    assert parent == c.source.id
    assert run.kind == "rerun"
    assert {run.started_from_session_id, run.started_from_seq} == {c.source.id, 7}

    assert Session.rerun_of(Sessions.get(run.session_id)) ==
             %{"session_id" => c.source.id, "seq" => 7}
  end

  test "a run that published moves the head when it sleeps, one that did not leaves it", c do
    trigger = rerun(c)

    silent = fire(trigger, c)
    sleep(c, silent.session_id, 11)
    assert Chain.head(trigger) == {c.source.id, 7}

    published = fire(trigger, c)
    :ok = Triggers.published(published.session_id, "art-weekly", 2)
    sleep(c, published.session_id, 13)
    assert Chain.head(trigger) == {published.session_id, 13}

    next = fire(trigger, c)
    assert {next.started_from_session_id, next.started_from_seq} == {published.session_id, 13}
  end

  test "a report with no archive, or from an older epoch, leaves the head", c do
    trigger = rerun(c)
    run = fire(trigger, c)
    :ok = Triggers.published(run.session_id, "art-weekly", 2)

    assert :ok = Chain.asleep(run.session_id, nil, 1)
    assert :ok = Chain.asleep(run.session_id, 9, 0)
    assert Chain.head(trigger) == {c.source.id, 7}
  end

  test "publishing again in a run's session moves the head to its later files", c do
    trigger = rerun(c)
    run = fire(trigger, c)
    :ok = Triggers.published(run.session_id, "art-weekly", 2)
    assert :ok = Chain.asleep(run.session_id, 9, 1)

    # Woken, changed, nothing published: the head stays at what was published.
    assert :ok = Chain.asleep(run.session_id, 12, 1)
    assert Chain.head(trigger) == {run.session_id, 9}

    :ok = Triggers.published(run.session_id, "art-weekly", 3)
    assert :ok = Chain.asleep(run.session_id, 15, 1)
    assert Chain.head(trigger) == {run.session_id, 15}
  end

  test "an erased source fails the run and says so", c do
    trigger = rerun(c)
    erase(c.source.id, "erased")
    flush()

    assert {:error, %{data: %{reason: reason}}} = Triggers.run_by_hand(trigger, c.ada.subject)
    assert reason =~ "the session its files come from was erased"

    assert [%Run{state: "failed", session_id: nil, reason: ^reason}] = Repo.all(Run)
    refute_received {:pushed, "session.activate", _}
  end

  test "a failed start's reason goes when the retry works", c do
    trigger = rerun(c)
    erase(c.source.id, "erased")
    assert {:error, _} = Triggers.fire(trigger, "api", "k-1", %{}, c.ada.subject)
    assert [%Run{reason: reason}] = Repo.all(Run)
    assert reason

    erase(c.source.id, "dormant")
    assert {:ok, %{run: run}} = Triggers.fire(trigger, "api", "k-1", %{}, c.ada.subject)
    assert run.reason == nil
    assert run.session_id
  end

  test "a client cannot name a source", c do
    assert {:ok, %{"session_id" => id}} =
             Harness.call(
               "session.create",
               %{
                 "profile" => "dev",
                 "fork" => %{"parent" => c.source.id, "seq" => 7, "reason" => "rerun"},
                 "rerun_from" => %{"session" => c.source.id, "seq" => 7}
               },
               %{user: c.ada, platform_admin?: false}
             )

    assert Sessions.get(id).parent_session_id == nil
  end

  test "a run is sensitive where its source is", c do
    trigger = rerun(c)

    Repo.update_all(from(s in Session, where: s.id == ^c.source.id),
      set: [
        sensitive_at: DateTime.utc_now(),
        sensitive_by: "person:ada@example.test"
      ]
    )

    run = fire(trigger, c)
    assert Sessions.get(run.session_id).sensitive_at
  end

  test "a rerun from before has no head and starts empty", c do
    trigger = rerun(c)

    Repo.update_all(from(m in Made, where: m.trigger_id == ^trigger.id),
      set: [head_session_id: nil, head_seq: nil, head_published_at: nil]
    )

    flush()
    run = fire(trigger, c)
    assert_receive {:pushed, "session.activate", pushed}, 5_000
    refute Map.has_key?(pushed, "fork")
    assert run.started_from_session_id == nil
    assert Triggers.trigger_json(trigger)["starts_from"] == nil
    assert Triggers.trigger_json(trigger)["kind"] == "rerun"

    :ok = Triggers.published(run.session_id, "art-weekly", 2)
    sleep(c, run.session_id, 13)
    assert Chain.head(trigger) == nil
  end

  # -- helpers ----------------------------------------------------------------

  # The owner's yes, which makes the trigger and keeps the head.
  defp rerun(c) do
    assert {:ok, %{"name" => name}} =
             Harness.call(
               "session.proposal.accept",
               %{"session_id" => c.source.id, "id" => "proposal-1"},
               %{user: c.ada, platform_admin?: false}
             )

    Triggers.get(c.team, name)
  end

  defp fire(trigger, c) do
    assert {:ok, %{run: run}} = Triggers.run_by_hand(trigger, c.ada.subject, later())
    run
  end

  # A second run of the same trigger by hand is the same one for a moment.
  defp later do
    n = System.unique_integer([:positive, :monotonic])
    DateTime.add(DateTime.utc_now(), n * 3600, :second)
  end

  # What a pod says as a session goes to sleep.
  defp sleep(c, session_id, seq) do
    session = Sessions.get(session_id)

    :ok =
      FakePod.say(c.pod, "session.dormant", %{
        "session_id" => session_id,
        "epoch" => session.epoch,
        "last_seq" => seq,
        "workspace_seq" => seq,
        "reason" => "dormant"
      })

    eventually(fn -> Sessions.get(session_id).state == "dormant" end, 5_000)
    # The head moves after the row does.
    _ = :sys.get_state(Troupe.Plane.Singleton)
    Process.sleep(100)
  end

  defp erase(id, state) do
    Repo.update_all(from(s in Session, where: s.id == ^id), set: [state: state])
  end

  defp flush do
    receive do
      {:pushed, _, _} -> flush()
    after
      200 -> :ok
    end
  end

  defp running(owner, team, pod) do
    {:ok, session} =
      Sessions.create(%{
        id: SessionId.generate(),
        owner_id: owner.id,
        owner_subject: owner.subject,
        team_id: team.id,
        profile: "dev",
        visibility: "private",
        state: "active",
        epoch: 1
      })

    {:ok, placed} = Sessions.place(session.id, Fleet.get_worker(pod.worker_id))
    placed
  end
end
