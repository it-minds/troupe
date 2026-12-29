defmodule Troupe.Worker.SlowFirstTurnTest do
  @moduledoc """
  A session the plane activates with a prompt on a pod that has just come up, whose root
  takes longer than a call's five seconds to prepare its first turn (#1538).

  The activation asks the root which repositories the session holds while the root is still
  preparing, and a root preparing a turn answers no call until it is done. What is checked
  is that the session goes on as one: the manager that activated it lives, the turn's events
  are stored, and a sealer is there to seal them. And, for any fault of the manager's own,
  that no tree runs on without one: a manager that crashes takes its tree with it, and an
  activation whose second manager went too stops the tree the first one left.
  """

  use Troupe.Worker.SessionCase, async: false

  import ExUnit.CaptureLog

  alias Troupe.LLM.Fake
  alias Troupe.Session.PlaneMemory
  alias Troupe.Worker.Plane.Commands

  @moduletag timeout: 120_000

  # Longer than the five seconds the read of the repositories waits for the root.
  @preparing_ms 6_000

  setup context do
    context = requires_tier(context)
    check = Application.get_env(:troupe_core, :plane_memory_check)

    on_exit(fn ->
      Application.delete_env(:troupe_worker, :session_defaults)

      if check,
        do: Application.put_env(:troupe_core, :plane_memory_check, check),
        else: Application.delete_env(:troupe_core, :plane_memory_check)

      try do
        Troupe.stop_session(context.session_id)
      catch
        :exit, _ -> :ok
      end
    end)

    context
  end

  test "the manager lives, the turn is stored and the sealer is still there", context do
    test = self()

    # The step of a turn's preparation that asks the plane whether the session's memory is
    # in force, slow as a plane link that has only just come up is.
    :ok =
      PlaneMemory.install_check(fn _session_id, _held ->
        send(test, :preparing)
        Process.sleep(@preparing_ms)
        {:ok, :current}
      end)

    fake = start_supervised!({Fake, steps: [{:text, "updated"}], default: {:text, "done"}})
    Application.put_env(:troupe_worker, :session_defaults, activation(context, fake: fake))

    push = %{
      "session_id" => context.session_id,
      "team" => context.team,
      "epoch" => 1,
      "profile" => "dev",
      "channel" => "stable",
      "prompt" => "update every dependency with a patch release"
    }

    assert {:ok, %{"activated" => true}} = Commands.handle("session.activate", push)
    assert_received :preparing

    manager = Sessions.whereis(context.session_id)
    assert is_pid(manager)
    ref = Process.monitor(manager)

    eventually(
      fn ->
        Enum.any?(Troupe.replay_from(context.session_id, 0), &(&1.type == "llm_response"))
      end,
      30_000
    )

    refute_received {:DOWN, ^ref, :process, ^manager, _reason}
    assert Sessions.whereis(context.session_id) == manager

    events = Troupe.replay_from(context.session_id, 0)

    # Activated once: a manager that went and was started again writes it twice.
    assert Enum.count(events, &(&1.type == "session_activated")) == 1
    assert Fake.call_count(fake) == 1

    # The sealer that started with the session is the one there now, and it seals the turn.
    %{sealer: sealer} = Manager.status(manager)
    assert is_pid(sealer) and Process.alive?(sealer)
    response = Enum.find(events, &(&1.type == "llm_response"))
    assert {:ok, %{sealed_through: sealed}} = Sealer.seal_now(sealer)
    assert sealed >= response.seq
  end

  describe "no agent runs on without its sealer" do
    test "a manager that crashes while its session is up takes the tree with it", context do
      assert {:ok, _} = activate(context)
      manager = Sessions.whereis(context.session_id)
      %{pid: tree, sealer: sealer} = Manager.status(manager)
      assert Process.alive?(tree)

      tree_ref = Process.monitor(tree)
      sealer_ref = Process.monitor(sealer)

      # A call it has no answer for: the manager raises, as on any fault of its own.
      capture_log(fn ->
        catch_exit(GenServer.call(manager, :no_such_call))
      end)

      assert_receive {:DOWN, ^tree_ref, :process, ^tree, _reason}, 30_000
      assert_receive {:DOWN, ^sealer_ref, :process, ^sealer, _reason}, 30_000
      eventually(fn -> Troupe.Registry.whereis({:session, context.session_id}) == nil end, 10_000)
    end

    test "an activation that fails twice once the tree is up leaves no tree", context do
      # A workspace whose `.git/info` is a file, as an agent's own command can leave one. An
      # activation with a repository at the root writes its exclude list there once the tree
      # is up, which raises in the first manager and in the one that takes the tree up again.
      File.mkdir_p!(Path.join(context.workspace, ".git"))
      File.write!(Path.join(context.workspace, ".git/info"), "")

      at_root = %{"owner" => "o", "name" => "r", "path" => "."}

      log =
        capture_log(fn ->
          assert {:error, {:activation_failed, _reason}} =
                   Sessions.activate(
                     context.session_id,
                     activation(context) ++ [repository: at_root]
                   )

          assert Sessions.whereis(context.session_id) == nil

          eventually(
            fn -> Troupe.Registry.whereis({:session, context.session_id}) == nil end,
            10_000
          )
        end)

      assert log =~ ".git/info"
    end
  end
end
