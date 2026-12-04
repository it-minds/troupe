defmodule Troupe.Gateway.SchedulesTest do
  @moduledoc """
  The schedules on this computer over the protocol (#1282): `schedule.put` keeps one,
  refusing a bad field by name; `schedule.list` lists it with when it runs next and whether
  the daemon starts at login; `schedule.set` switches it; `schedule.run` starts its session,
  which the daemon puts under Local only and whose row in `session.list` names the
  schedule; `schedule.remove` takes it away. Each is the admin scope's but the list, and a
  daemon with no clock, a pod, refuses them all.
  """

  use ExUnit.Case, async: false

  import Troupe.Eventually

  alias Troupe.Gateway.{Dispatch, LocalOnly}
  alias Troupe.Schedules.Clock

  @moduletag timeout: 60_000

  setup do
    base =
      Path.join(System.tmp_dir!(), "troupe-gw-schedules-#{System.unique_integer([:positive])}")

    state_dir = Path.join(base, "state")
    workspace = Path.join(base, "workspace")
    File.mkdir_p!(state_dir)
    File.mkdir_p!(workspace)
    previous = System.get_env("TROUPE_STATE_HOME")
    System.put_env("TROUPE_STATE_HOME", state_dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("TROUPE_STATE_HOME", previous),
        else: System.delete_env("TROUPE_STATE_HOME")

      File.rm_rf!(base)
    end)

    %{state_dir: state_dir, workspace: workspace}
  end

  defp context(scope) do
    %Dispatch.Context{
      principal: %{
        "subject" => "someone@example.test",
        "display_name" => "Someone",
        "kind" => "user"
      },
      scopes: if(scope == :admin, do: [:observe, :control, :admin], else: [:observe]),
      connection: self(),
      next_subscription_id: "sub-1"
    }
  end

  defp start_clock(context) do
    start_supervised!(LocalOnly)
    fake = start_supervised!({Troupe.LLM.Fake, steps: [], default: {:text, "done"}})

    start_supervised!(
      {Clock,
       timer: false,
       on_start: &LocalOnly.scheduled/1,
       session: [
         fake: fake,
         config_overrides: [provider: "fake", model: "fake-model", state_dir: context.state_dir]
       ]}
    )
  end

  defp call(method, params, scope \\ :admin),
    do:
      Dispatch.call(
        method,
        Map.put(params, "command_id", "c-#{System.unique_integer([:positive])}"),
        context(scope)
      )

  test "put, list, switch, run and remove one; its run is under Local only and named in the list",
       context do
    start_clock(context)

    assert {:error, %{message: "invalid_params", data: %{field: "cron"}}} =
             call("schedule.put", %{
               "name" => "nightly",
               "cron" => "0 25 * * *",
               "workspace" => context.workspace,
               "prompt" => "x"
             })

    assert {:ok,
            %{
              "created" => true,
              "schedule" => %{"name" => "nightly", "enabled" => true, "next_at" => next}
            }} =
             call("schedule.put", %{
               "name" => "nightly",
               "cron" => "0 2 * * *",
               "workspace" => context.workspace,
               "prompt" => "say what changed"
             })

    assert next =~ ~r/T02:00:00Z$/

    assert {:ok, %{"schedules" => [%{"name" => "nightly"}], "at_login" => at_login}} =
             Dispatch.call("schedule.list", %{}, context(:observe))

    assert is_boolean(at_login)

    assert {:ok, %{"schedule" => %{"enabled" => false}}} =
             call("schedule.set", %{"name" => "nightly", "enabled" => false})

    assert {:error, %{message: "forbidden"}} =
             call("schedule.run", %{"name" => "nightly"}, :observe)

    assert {:ok, %{"outcome" => "started", "session_id" => sid}} =
             call("schedule.run", %{"name" => "nightly"})

    assert LocalOnly.session?(sid)

    eventually(
      fn ->
        {:ok, %{"schedules" => [s]}} = Dispatch.call("schedule.list", %{}, context(:observe))
        s["last_run"]["ended"] == "done"
      end,
      15_000
    )

    {:ok, %{"sessions" => rows}} = Dispatch.call("session.list", %{}, context(:observe))

    assert %{"origin" => %{"kind" => "schedule", "schedule" => "nightly"}} =
             Enum.find(rows, &(&1["id"] == sid))

    assert {:ok, %{"removed" => true}} = call("schedule.remove", %{"name" => "nightly"})
    assert {:error, %{message: "not_found"}} = call("schedule.remove", %{"name" => "nightly"})
    Troupe.stop_session(sid)
  end

  test "a daemon with no clock refuses them, saying a schedule there is a trigger", _context do
    assert {:error, %{message: "forbidden", data: %{reason: reason}}} =
             Dispatch.call("schedule.list", %{}, context(:observe))

    assert reason =~ "trigger"
  end
end
