defmodule Troupe.Worker.PlaneLinkTest do
  @moduledoc """
  The control channel, end to end, with a real plane on the other end of the socket.

  Three things are being checked that neither side can check alone: that every head a
  worker seals reaches the plane's index with the same hash, that nothing a session said
  crosses the wire on the way, and that losing the plane is something a worker recovers
  from by itself.

  It also takes the plane's `session.archive` to a real pod, because what that method
  answers is the row after the pod's own report of its dormancy, and the report has to
  cross the socket before the answer does.
  """

  use Troupe.Worker.SessionCase, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Troupe.LLM.Fake
  alias Troupe.Plane.Control.{Connection, Connections, Listener}
  alias Troupe.Plane.{Fleet, Harness, Identity, Placement, Repo}
  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Sessions, as: PlaneSessions
  alias Troupe.Plane.Sessions.Session, as: PlaneSession
  alias Troupe.Worker.Plane.Link
  alias Troupe.Worker.PlaneHelper
  alias Troupe.Worker.RecordingProxy

  @moduletag timeout: 180_000

  @marker "pineapple-on-pizza-9137"

  setup context do
    context = requires_tier(context)

    if Process.whereis(Repo) do
      owner = Sandbox.start_owner!(Repo, shared: true)
      on_exit(fn -> Sandbox.stop_owner(owner) end)

      start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
      start_supervised!(Connections)
      start_supervised!(Troupe.Plane.Singleton)
      start_supervised!({Listener, port: 0, verify: &verify/1})

      {:ok, _} =
        PlaneSessions.create(%{
          id: context.session_id,
          owner_subject: "someone@example.test",
          profile: "dev",
          epoch: 1
        })

      Map.put(context, :port, Listener.port())
    else
      flunk("no database for the plane; bring one up with `scripts/dev-up`")
    end
  end

  describe "enrolling" do
    test "the worker dials the plane and the fleet records the pod", context do
      link = start_link!(context)

      eventually(fn -> Link.connected?(link) end, 10_000)
      assert Link.info(link).profile == "dev"

      assert [worker] = Fleet.list_workers("dev")
      assert worker.pod_name == "troupe-w-dev-0"
      assert worker.healthy

      # And it has asked whether it reaches its object store, which it does.
      eventually(fn -> Link.info(link).object_store == :ok end, 10_000)
    end

    test "a worker that cannot reach its object store says so when it enrols", context do
      # Nothing listens on port 1: refused at once, where a policy that drops the
      # connection makes the same failure wait out a connect timeout.
      store = %{context.store | endpoint: "http://127.0.0.1:1"}

      log =
        capture_log(fn ->
          link = start_link!(context, store: store)
          eventually(fn -> Link.info(link).object_store != nil end, 10_000)

          assert {:error, {:object_store_unreachable, "http://127.0.0.1:1", :econnrefused}} =
                   Link.info(link).object_store
        end)

      assert log =~ "this pod cannot use its object store"
      assert log =~ "http://127.0.0.1:1"
    end

    test "a heartbeat carries how much of the volume is gone", context do
      link = start_link!(context, heartbeat_ms: 100)
      eventually(fn -> Link.connected?(link) end, 10_000)

      eventually(fn ->
        case Fleet.list_workers("dev") do
          [%{disk_total_bytes: total}] when total > 0 -> true
          _ -> false
        end
      end, 10_000)
    end

    test "a heartbeat carries the container's memory and CPU as its cgroup counts them", context do
      cgroup = Path.join(context.base, "cgroup")
      File.mkdir_p!(cgroup)
      File.write!(Path.join(cgroup, "memory.current"), "536870912\n")
      File.write!(Path.join(cgroup, "cpu.stat"), "usage_usec 1000000\n")

      link = start_link!(context, heartbeat_ms: 100, cgroup_root: cgroup)
      eventually(fn -> Link.connected?(link) end, 10_000)

      # Memory from the first heartbeat; the CPU from the second, a rate since the first.
      eventually(fn ->
        case Fleet.list_workers("dev") do
          [%{memory_bytes: 536_870_912, cpu_millicores: cpu}] when is_integer(cpu) -> true
          _ -> false
        end
      end, 10_000)
    end
  end

  describe "sealed heads" do
    test "every head a worker seals reaches the plane with the same hash", context do
      link = start_link!(context)
      eventually(fn -> Link.connected?(link) end, 10_000)

      assert {:ok, _} = activate(context, report: Link.reporter(link))
      run_turn(context.session_id, "hello")
      run_turn(context.session_id, "and again")

      worker_head = Sealer.status(Sessions.whereis(context.session_id) |> Manager.status() |> Map.fetch!(:sealer))

      eventually(fn ->
        session = PlaneSessions.get(context.session_id)
        session && session.last_seq == worker_head.sealed_through
      end, 10_000)

      session = PlaneSessions.get(context.session_id)
      assert session.head_hash == worker_head.head_hash

      # Every segment, not just the last: the plane's anchors are what a rebuild checks
      # object storage against, so a missing one is a hole nobody would notice.
      anchors = PlaneSessions.anchors(context.session_id)
      assert length(anchors) >= 2
      assert List.last(anchors).last_seq == worker_head.sealed_through
      assert Enum.all?(anchors, &(&1.object_key =~ "sessions/#{context.session_id}/segments/"))

      # Contiguous: each anchor carries on from the one before it.
      assert anchors |> Enum.map(&{&1.first_seq, &1.last_seq}) |> contiguous?()
    end

    test "going dormant tells the plane where the session got to", context do
      link = start_link!(context)
      eventually(fn -> Link.connected?(link) end, 10_000)

      assert {:ok, _} = activate(context, report: Link.reporter(link))
      run_turn(context.session_id, "hello")
      assert {:ok, sealed} = Sessions.dormant(context.session_id)

      eventually(fn -> PlaneSessions.get(context.session_id).state == "dormant" end, 10_000)

      session = PlaneSessions.get(context.session_id)
      assert session.last_seq == sealed.sealed_through
      assert session.head_hash == sealed.head_hash
    end
  end

  describe "what may not cross" do
    test "nothing a session said appears in the control traffic", context do
      {proxy, port} = start_proxy!(context.port)
      link = start_link!(context, port: port)
      eventually(fn -> Link.connected?(link) end, 10_000)

      assert {:ok, _} = activate(context, report: Link.reporter(link))
      run_turn(context.session_id, @marker)
      assert {:ok, _} = Sessions.dormant(context.session_id)

      eventually(fn -> PlaneSessions.get(context.session_id).state == "dormant" end, 10_000)

      captured = RecordingProxy.captured(proxy)

      # The marker went through the session as input and is in object storage. It must
      # not be anywhere in what the worker told the plane.
      assert captured =~ "session.sealed"
      refute captured =~ @marker

      # And it is not in the plane's database either.
      refute inspect(PlaneSessions.get(context.session_id)) =~ @marker
      refute inspect(PlaneSessions.anchors(context.session_id)) =~ @marker
    end
  end

  describe "losing the plane" do
    test "the link comes back on its own when the listener returns", context do
      link = start_link!(context)
      eventually(fn -> Link.connected?(link) end, 10_000)
      connects = Link.info(link).connects

      # The plane goes away and comes back on the same address, which is what a killed
      # replica behind a Service looks like from here. Its connections go with it: a
      # listener that stops does not close the sockets it has already handed over.
      port = context.port
      PlaneHelper.stop_plane()
      eventually(fn -> not Link.connected?(link) end, 10_000)

      start_supervised!(Connections)
      start_supervised!({Listener, port: port, verify: &verify/1})

      # The done item allows ten seconds. The reconnect is bounded well inside that so
      # that the measurement is of the worker's backoff and not of the test's patience.
      eventually(fn -> Link.connected?(link) end, 10_000)
      assert Link.info(link).connects > connects
    end

    test "reports made while the plane is down are delivered when it returns", context do
      link = start_link!(context)
      eventually(fn -> Link.connected?(link) end, 10_000)

      assert {:ok, _} = activate(context, report: Link.reporter(link))

      port = context.port
      PlaneHelper.stop_plane()
      eventually(fn -> not Link.connected?(link) end, 10_000)

      # Sealing does not depend on the plane being up, so this still reaches object
      # storage — and the report for it waits in the link.
      run_turn(context.session_id, "while the plane was down")
      head = Sealer.status(Sessions.whereis(context.session_id) |> Manager.status() |> Map.fetch!(:sealer))
      assert head.sealed_through > 0

      start_supervised!(Connections)
      start_supervised!({Listener, port: port, verify: &verify/1})

      # Not the done item's ten seconds: that claim is about the worker's backoff and
      # the test above measures it, with a plane that was down for no time at all. Here
      # the plane was down for a whole turn and a seal, and this wait is incidental to
      # what is being proved — so it gets a budget that a loaded runner cannot miss,
      # rather than one that turns scheduler starvation into a red suite.
      eventually(fn -> Link.connected?(link) end, 30_000)

      eventually(fn ->
        session = PlaneSessions.get(context.session_id)
        session && session.last_seq == head.sealed_through
      end, 10_000)
    end
  end

  describe "what the plane may push" do
    test "activate, dormant and drain, each of them twice", context do
      link = start_link!(context)
      eventually(fn -> Link.connected?(link) end, 10_000)

      connection = eventually(fn -> List.first(Connections.for_profile("dev")) end, 10_000)

      fake = start_supervised!({Fake, steps: [], default: {:text, "done"}})
      defaults = activation(context, fake: fake, report: Link.reporter(link))
      Application.put_env(:troupe_worker, :session_defaults, defaults)
      on_exit(fn -> Application.delete_env(:troupe_worker, :session_defaults) end)

      params = %{"session_id" => context.session_id, "team" => context.team, "epoch" => 1}

      assert {:ok, result} = push(connection, "session.activate", params)
      assert result["activated"]
      assert Sessions.active_count() == 1

      # Idempotent: the plane retries on a reconnect without knowing whether the first
      # attempt landed.
      assert {:ok, _} = push(connection, "session.activate", params)
      assert Sessions.active_count() == 1

      assert {:ok, _} = push(connection, "drain", %{})
      assert Sessions.active_ids() == []

      assert {:ok, again} = push(connection, "session.dormant", params)
      assert again["already_dormant"]
    end

    test "session.dormant puts a running session to sleep, and the plane has heard by the answer",
         context do
      link = start_link!(context)
      eventually(fn -> Link.connected?(link) end, 10_000)
      connection = eventually(fn -> List.first(Connections.for_profile("dev")) end, 10_000)

      assert {:ok, _} = activate(context, report: Link.reporter(link))
      run_turn(context.session_id, "hello")

      params = %{"session_id" => context.session_id}
      assert {:ok, slept} = push(connection, "session.dormant", params)
      assert slept["last_seq"] > 0

      assert Sessions.whereis(context.session_id) == nil
      refute File.exists?(context.workspace)

      # Not `eventually`: the pod reports its dormancy down the same socket before it
      # answers, which is what lets the plane's `session.archive` answer with the row.
      session = PlaneSessions.get(context.session_id)
      assert session.state == "dormant"
      assert session.last_seq == slept["last_seq"]

      assert {:ok, again} = push(connection, "session.dormant", params)
      assert again["already_dormant"]
    end
  end

  describe "archiving through the plane" do
    test "the owner's session.archive reaches the pod and the session goes dormant", context do
      link = start_link!(context)
      eventually(fn -> Link.connected?(link) end, 10_000)

      assert {:ok, _} = activate(context, report: Link.reporter(link))
      run_turn(context.session_id, "hello")

      # On this pod as far as the plane knows, the way `session.create` puts it there: placed,
      # then `active` once the pod has answered.
      assert {:ok, %{worker: worker}} = Placement.reserve("dev", context.session_id)
      assert {:ok, _} = PlaneSessions.admitted(context.session_id)

      owner = %User{subject: "someone@example.test"}

      assert {:ok, archived} =
               Harness.call(
                 "session.archive",
                 %{"session_id" => context.session_id},
                 %{user: owner, platform_admin?: false}
               )

      # The pod's copy: no tree, and nothing in plaintext on its volume.
      assert Sessions.whereis(context.session_id) == nil
      refute File.exists?(context.workspace)

      # The answer is the row after the pod's own report: dormant, off the pod, at the
      # head it sealed last.
      {:ok, manifest} = Storage.get_manifest(context.store, context.session_id)
      assert archived["state"] == "dormant"
      assert archived["last_seq"] == manifest["last_seq"]
      assert archived["head_hash"] == manifest["head_hash"]
      assert PlaneSessions.on_worker(worker.id) == []
    end
  end

  describe "a grant taken away" do
    test "stops the session on its pod, and the pod's report of it leaves it read-only",
         context do
      link = start_link!(context)
      eventually(fn -> Link.connected?(link) end, 10_000)
      connection = eventually(fn -> List.first(Connections.for_profile("dev")) end, 10_000)

      {:ok, group} =
        Identity.upsert_group(%{external_id: "engineering", display_name: "engineering"})

      {:ok, team} = Identity.enable_team(group, %{"name" => "engineering"})
      {:ok, _} = Identity.grant(team, "dev")

      {:ok, _} =
        context.session_id
        |> PlaneSessions.get()
        |> PlaneSession.changeset(%{team_id: team.id})
        |> Repo.update()

      assert {:ok, _} = activate(context, report: Link.reporter(link))
      run_turn(context.session_id, "hello")
      assert {:ok, %{worker: _}} = Placement.reserve("dev", context.session_id)
      assert {:ok, _} = PlaneSessions.admitted(context.session_id)

      :ok = Identity.revoke(team, "dev")

      # The pod's copy goes the way an archive's does: sealed, uploaded, and gone from here.
      eventually(fn -> Sessions.whereis(context.session_id) == nil end, 10_000)
      eventually(fn -> not File.exists?(context.workspace) end, 10_000)

      # One more round trip on the same socket, so the dormancy report the pod sent before
      # it deleted its copy has reached the plane.
      assert {:ok, %{"pong" => true}} = push(connection, "ping", %{})

      {:ok, manifest} = Storage.get_manifest(context.store, context.session_id)
      session = PlaneSessions.get(context.session_id)
      assert session.state == "read_only"
      assert is_nil(session.worker_id)
      assert session.last_seq == manifest["last_seq"]
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp start_link!(context, opts \\ []) do
    start_supervised!(
      {Link,
       [
         name: nil,
         host: "127.0.0.1",
         port: Keyword.get(opts, :port, context.port),
         token: "dev-token",
         disk_path: context.base,
         claims: %{
           "pod_name" => "troupe-w-dev-0",
           "capacity" => 4,
           "disk_total_bytes" => 1_000_000,
           "version" => "test"
         }
       ] ++ Keyword.take(opts, [:heartbeat_ms, :store, :cgroup_root])}
    )
  end

  defp start_proxy!(upstream) do
    proxy = start_supervised!({RecordingProxy, upstream: upstream})
    {proxy, RecordingProxy.port(proxy)}
  end

  defp push(connection, method, params) do
    Connection.request(connection, method, params, 60_000)
  end

  defp verify("dev-token") do
    {:ok,
     %{profile: "dev", namespace: "troupe-w-dev", pod_name: nil, service_account: "troupe-worker"}}
  end

  defp verify(_token), do: {:error, :unauthenticated}

  defp contiguous?(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [{_, last}, {first, _}] -> first == last + 1 end)
  end
end
