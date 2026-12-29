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
  alias Troupe.Sessions.Storage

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

  describe "a rerun turned on before there were heads" do
    setup c do
      store = own_object_bucket_on_exit()
      trigger = rerun(c)

      Repo.update_all(from(m in Made, where: m.trigger_id == ^trigger.id),
        set: [head_session_id: nil, head_seq: nil, head_published_at: nil]
      )

      flush()
      %{store: store, trigger: trigger}
    end

    test "starts from the newest files of the session it was turned on in, and the lists say so",
         c do
      archive(c, c.source.id, 3)
      archive(c, c.source.id, 9)

      assert Chain.head(c.trigger) == {c.source.id, 9}
      from = %{"session_id" => c.source.id, "seq" => 9}
      assert Triggers.trigger_json(c.trigger)["starts_from"] == from

      assert {:ok, %{"triggers" => [%{"starts_from" => ^from}]}} =
               Harness.call("trigger.own.list", %{}, %{user: c.ada, platform_admin?: false})

      run = fire(c.trigger, c)
      assert_receive {:pushed, "session.activate", %{"fork" => fork}}, 5_000
      assert %{"parent" => parent, "seq" => 9, "reason" => "rerun"} = fork
      assert parent == c.source.id
      assert {run.started_from_session_id, run.started_from_seq} == {c.source.id, 9}
    end

    test "gets a head from the first run that publishes, and none from one that does not", c do
      archive(c, c.source.id, 9)

      silent = fire(c.trigger, c)
      sleep(c, silent.session_id, 11)
      assert Repo.get_by(Made, trigger_id: c.trigger.id).head_session_id == nil

      published = fire(c.trigger, c)
      :ok = Triggers.published(published.session_id, "art-weekly", 2)
      sleep(c, published.session_id, 13)

      assert %Made{head_session_id: id, head_seq: 13, head_published_at: %DateTime{}} =
               Repo.get_by(Made, trigger_id: c.trigger.id)

      assert id == published.session_id
    end

    test "keeps that session from the sweep until a run gives it a head", c do
      assert c.source.id in Repo.all(Chain.heads())
    end

    test "starts empty where that session was erased, which fails no run", c do
      archive(c, c.source.id, 9)

      for state <- ["erasure_pending", "erased"] do
        erase(c.source.id, state)
        assert Chain.source(c.trigger) == {:ok, nil}
        assert Triggers.trigger_json(c.trigger)["starts_from"] == nil
      end

      run = fire(c.trigger, c)
      assert_receive {:pushed, "session.activate", pushed}, 5_000
      refute Map.has_key?(pushed, "fork")
      assert run.started_from_session_id == nil
      assert Triggers.trigger_json(c.trigger)["kind"] == "rerun"
    end

    test "starts empty where that session never stored files", c do
      assert Chain.source(c.trigger) == {:ok, nil}
      assert Chain.head(c.trigger) == nil
    end

    test "does not start empty because storage could not be read", c do
      config = Application.get_env(:troupe_protocol, :object_store)
      unreadable = Keyword.put(config, :bucket, "none-1634")
      Application.put_env(:troupe_protocol, :object_store, unreadable)
      on_exit(fn -> Application.put_env(:troupe_protocol, :object_store, config) end)

      assert {:error, %{data: %{reason: reason}}} = Triggers.run_by_hand(c.trigger, c.ada.subject)
      assert reason =~ "could not be read"
      assert [%Run{state: "failed", session_id: nil}] = Repo.all(Run)
      assert Chain.head(c.trigger) == nil
    end
  end

  describe "a rerun's run that ends without publishing" do
    test "is done and says it published none, until it publishes", c do
      trigger = rerun(c)
      run = fire(trigger, c)

      :ok = Triggers.turn_ended(run.session_id, nil)

      assert %Run{outcome: "done", reason: "ended without publishing a version"} =
               Repo.get(Run, run.id)

      :ok = Triggers.published(run.session_id, "art-weekly", 2)
      assert %Run{outcome: "done", reason: nil} = Repo.get(Run, run.id)

      :ok = Triggers.turn_ended(run.session_id, nil)
      assert %Run{reason: nil} = Repo.get(Run, run.id)
    end

    test "says so however it came to rest well, and keeps a failure's own reason", c do
      trigger = rerun(c)

      asleep = fire(trigger, c)
      session = %{Sessions.get(asleep.session_id) | status: "done", done_reason: "finished"}

      assert %Run{outcome: "done", reason: "ended without publishing a version"} =
               Triggers.record_end(asleep, session)

      sleep(c, asleep.session_id, 5)

      looped = fire(trigger, c)
      :ok = Triggers.loop_stopped(looped.session_id, "agent_done")
      assert %Run{reason: "ended without publishing a version"} = Repo.get(Run, looped.id)

      sleep(c, looped.session_id, 6)

      failed = fire(trigger, c)
      :ok = Triggers.turn_ended(failed.session_id, "tool_failures")
      assert %Run{outcome: "failed", reason: reason} = Repo.get(Run, failed.id)
      assert reason =~ "tools failed"
    end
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

  # The names are what a listing reads; nothing here opens an archive.
  defp archive(c, session_id, seq) do
    {:ok, _} =
      Storage.put_workspace(c.store, session_id, :crypto.strong_rand_bytes(32), seq, "files")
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
