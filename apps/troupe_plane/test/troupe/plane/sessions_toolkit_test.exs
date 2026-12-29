defmodule Troupe.Plane.SessionsToolkitTest do
  @moduledoc """
  The configuration bundle a session's last turn ran with (#1562): a pod names it with the
  turn's `session.memory.read`, the plane keeps it on the session's row, moved on by the next
  turn, and the session list says whether it is the channel's current bundle now.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{Admin, Bundles, FakePod, Fleet, Sessions}
  alias Troupe.Plane.Control.{Connections, Listener}
  alias Troupe.Plane.Sessions.Toolkit

  @moduletag timeout: 60_000

  setup do
    start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
    start_supervised!(Connections)
    start_supervised!(Troupe.Plane.Singleton)
    start_supervised!({Listener, port: 0, verify: &FakePod.verify/1})

    Application.put_env(:troupe_plane, :platform_admin_group, "platform")
    on_exit(fn -> Application.delete_env(:troupe_plane, :platform_admin_group) end)

    {:ok, _} = Fleet.put_profile(%{name: "dev", config_bundle_channel: "stable", replicas: 1})
    root = Admin.actor_for(person("root@example.test", ["platform"]))
    team = team_with_grant("engineering", "dev", name: "engineering")
    ada = person("ada@example.test", ["engineering"])

    worker = enrolled(Listener.port(), "dev-token", "troupe-w-dev-0")
    answer_index(worker, [])
    [pod] = Fleet.list_workers("dev")

    %{root: root, team: team, ada: ada, worker: worker, pod: pod}
  end

  test "a turn on version N is current until the channel publishes N+1, then behind without another turn",
       context do
    {:ok, v1} = Bundles.publish("stable", %{"agents" => ["build"]}, announce: false)
    {:ok, _} = session("s-kit", context, bundle_version: 1, bundle_channel: "stable")

    # Before any turn on a pod, the row carries nothing: not a pin, not a word.
    assert Toolkit.last_turn(Sessions.get("s-kit")) == nil
    assert listed("s-kit", context).toolkit == nil

    assert {:ok, %{"current" => true}} =
             call(context.worker, "session.memory.read", %{
               "session_id" => "s-kit",
               "documents" => [],
               "bundle" => %{"version" => 1, "hash" => v1.hash}
             })

    assert %{version: 1, hash: hash, at: %DateTime{}} = Toolkit.last_turn(Sessions.get("s-kit"))
    assert hash == v1.hash
    assert %{version: 1, hash: ^hash, at: %DateTime{}, standing: "current"} = listed("s-kit", context).toolkit

    # The channel moves on; the session has had no turn since, so its last turn is behind.
    {:ok, v2} = Bundles.publish("stable", %{"agents" => ["build", "plan"]}, announce: false)
    assert v2.version == 2
    assert %{version: 1, hash: ^hash, standing: "behind"} = listed("s-kit", context).toolkit

    # Its next turn, on the new version, moves the record on: one row per session, never a
    # history.
    assert {:ok, _} =
             call(context.worker, "session.memory.read", %{
               "session_id" => "s-kit",
               "documents" => [],
               "bundle" => %{"version" => 2, "hash" => v2.hash}
             })

    assert %{version: 2, standing: "current"} = listed("s-kit", context).toolkit
    assert Sessions.get("s-kit").bundle_version == 1
  end

  test "a turn that names no bundle keeps the row; the channel is the profile's where the row names none; retired is behind",
       context do
    {:ok, v1} = Bundles.publish("stable", %{"agents" => ["build"]}, announce: false)
    {:ok, _} = session("s-none", context, bundle_version: nil, bundle_channel: nil)

    # A session pinned to nothing names no bundle, and one that names a version without its
    # hash is not a bundle the turn can be said to have run with.
    for bundle <- [nil, %{"version" => 1}, %{"version" => "1", "hash" => v1.hash}] do
      params = %{"session_id" => "s-none", "documents" => []}
      params = if bundle, do: Map.put(params, "bundle", bundle), else: params
      assert {:ok, %{"current" => true}} = call(context.worker, "session.memory.read", params)
      assert Toolkit.last_turn(Sessions.get("s-none")) == nil
    end

    assert listed("s-none", context).toolkit == nil

    # A row from before the pin's channel was recorded takes its profile's channel.
    assert {:ok, _} =
             call(context.worker, "session.memory.read", %{
               "session_id" => "s-none",
               "documents" => [],
               "bundle" => %{"version" => 1, "hash" => v1.hash}
             })

    assert %{version: 1, standing: "current"} = listed("s-none", context).toolkit

    # A channel with nothing current, every version retired, leaves the turn behind.
    {:ok, _} = Bundles.retire("stable", 1)
    assert %{version: 1, standing: "behind"} = listed("s-none", context).toolkit
  end

  test "a turn is judged against the channel the profile follows now, not the one the session was pinned on",
       context do
    {:ok, v1} = Bundles.publish("stable", %{"agents" => ["build"]}, announce: false)
    {:ok, _} = session("s-moved", context, bundle_version: 1, bundle_channel: "stable")

    assert {:ok, _} =
             call(context.worker, "session.memory.read", %{
               "session_id" => "s-moved",
               "documents" => [],
               "bundle" => %{"version" => 1, "hash" => v1.hash}
             })

    assert %{standing: "current"} = listed("s-moved", context).toolkit

    {:ok, _} = Bundles.publish("beta", %{"agents" => ["plan"]}, announce: false)
    {:ok, _} = Fleet.put_profile(%{name: "dev", config_bundle_channel: "beta", replicas: 1})

    assert %{standing: "behind"} = listed("s-moved", context).toolkit
  end

  # -- helpers ----------------------------------------------------------------

  defp session(id, context, pin) do
    Sessions.create(
      Map.merge(
        %{
          id: id,
          owner_subject: context.ada.subject,
          owner_id: context.ada.id,
          team_id: context.team.id,
          profile: "dev"
        },
        Map.new(pin)
      )
    )
    |> tap(fn {:ok, _} -> {:ok, _} = started_on(id, context.pod) end)
  end

  defp listed(id, context) do
    {:ok, listed} = Admin.sessions_list(context.root)
    Enum.find(listed, &(&1.id == id)) || flunk("#{id} is not in the session list")
  end

  defp connect(port) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :line])
    %{socket: socket, id: :counters.new(1, [])}
  end

  defp enrolled(port, token, pod_name) do
    worker = connect(port)

    {:ok, _} =
      call(worker, "enrol", %{
        "token" => FakePod.token(token),
        "pod_name" => pod_name,
        "capacity" => 4,
        "disk_total_bytes" => 1000
      })

    worker
  end

  defp answer_index(worker, sessions, attempts \\ 8)
  defp answer_index(_worker, _sessions, 0), do: flunk("no session.index request arrived")

  defp answer_index(worker, sessions, attempts) do
    case read(worker) do
      %{"method" => "session.index", "id" => id} ->
        :ok =
          :gen_tcp.send(worker.socket, [
            Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => %{"sessions" => sessions}}),
            "\n"
          ])

      _other ->
        answer_index(worker, sessions, attempts - 1)
    end
  end

  defp call(worker, method, params) do
    :counters.add(worker.id, 1, 1)
    id = :counters.get(worker.id, 1)

    :ok =
      :gen_tcp.send(worker.socket, [
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}),
        "\n"
      ])

    case answer(worker, id) do
      %{"result" => result} -> {:ok, result}
      %{"error" => error} -> {:error, error}
      other -> {:error, other}
    end
  end

  defp answer(worker, id) do
    case read(worker) do
      %{"method" => _method} -> answer(worker, id)
      %{"id" => ^id} = message -> message
      other -> other
    end
  end

  defp read(worker, timeout \\ 5_000) do
    {:ok, line} = :gen_tcp.recv(worker.socket, 0, timeout)
    line |> String.split("\n", trim: true) |> hd() |> Jason.decode!()
  end
end
