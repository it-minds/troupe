defmodule Troupe.SchedulesTest do
  @moduledoc """
  The table of schedules on this computer (#1282): written whole beside `sessions/` and read
  back as it was put; a name, a cron, a workspace, a prompt and an allow list checked before
  anything is written, each refusal naming its field; an edit is a put of the same name that
  keeps the switch and the record.
  """

  use ExUnit.Case, async: true

  alias Troupe.Config.Permissions
  alias Troupe.Schedules

  setup do
    base = Path.join(System.tmp_dir!(), "troupe-schedules-#{System.unique_integer([:positive])}")
    workspace = Path.join(base, "work")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf!(base) end)
    %{opts: [state_dir: Path.join(base, "state")], workspace: workspace, base: base}
  end

  defp fields(context, extra \\ %{}) do
    Map.merge(
      %{
        "name" => "nightly-tests",
        "cron" => "0 2 * * *",
        "workspace" => context.workspace,
        "prompt" => "run the tests and say what failed",
        "allow" => ["shell(mix test)", "web_fetch"]
      },
      extra
    )
  end

  test "a put is written beside the sessions and read back as it was", context do
    {:ok, put, true} = Schedules.put(fields(context), context.opts)

    assert Schedules.path(context.opts[:state_dir]) ==
             Path.join(context.opts[:state_dir], "schedules.json")

    assert File.exists?(Schedules.path(context.opts[:state_dir]))
    assert [read] = Schedules.list(context.opts)
    assert read == put

    assert %{
             "name" => "nightly-tests",
             "cron" => "0 2 * * *",
             "agent" => nil,
             "allow" => ["shell(mix test)", "web_fetch"],
             "budget_micros" => 1_000_000,
             "max_turns" => 40,
             "enabled" => true,
             "last_run" => nil,
             "last_skip" => nil
           } = read

    assert Schedules.next_at(read, ~U[2026-12-04 01:30:00Z]) == "2026-12-04T02:00:00Z"
  end

  test "an edit sends what changes; the switch and the record stay", context do
    {:ok, _put, true} = Schedules.put(fields(context), context.opts)
    {:ok, _off} = Schedules.set_enabled("nightly-tests", false, context.opts)

    run = %{
      "at" => "2026-12-04T02:00:00Z",
      "session_id" => "S1",
      "ended" => "done",
      "detail" => nil
    }

    {:ok, _recorded} = Schedules.record("nightly-tests", run, context.opts)

    {:ok, edited, false} =
      Schedules.put(%{"name" => "nightly-tests", "cron" => "30 2 * * 1-5"}, context.opts)

    assert edited["cron"] == "30 2 * * 1-5"
    assert edited["prompt"] == "run the tests and say what failed"
    assert edited["enabled"] == false
    assert edited["last_run"] == run
  end

  test "each field is checked before anything is written, the field named", context do
    refused = fn extra -> Schedules.put(fields(context, extra), context.opts) end

    assert {:error, "name", _} = refused.(%{"name" => "Nightly Tests"})
    assert {:error, "name", _} = refused.(%{"name" => "-x"})
    assert {:error, "cron", sentence} = refused.(%{"cron" => "0 25 * * *"})
    assert sentence =~ "hour"
    assert {:error, "cron", _} = refused.(%{"cron" => "daily"})
    assert {:error, "workspace", _} = refused.(%{"workspace" => Path.join(context.base, "gone")})
    assert {:error, "workspace", _} = refused.(%{"workspace" => "relative/dir"})
    assert {:error, "prompt", _} = refused.(%{"prompt" => "  "})
    assert {:error, "allow", sentence} = refused.(%{"allow" => ["mcp.server.tool"]})
    assert sentence =~ "mcp(server.tool)"
    assert {:error, "allow", _} = refused.(%{"allow" => Enum.map(1..17, &"shell(t#{&1})")})
    assert {:error, "budget_micros", _} = refused.(%{"budget_micros" => 0})
    assert {:error, "budget_micros", _} = refused.(%{"budget_micros" => 50_000_001})
    assert {:error, "max_turns", _} = refused.(%{"max_turns" => 0})

    assert Schedules.list(context.opts) == []
    refute File.exists?(Schedules.path(context.opts[:state_dir]))
  end

  test "a run's end is written only over its own record", context do
    {:ok, _put, true} = Schedules.put(fields(context), context.opts)
    first = %{"at" => "a", "session_id" => "S1", "ended" => "running", "detail" => nil}
    second = %{"at" => "b", "session_id" => "S2", "ended" => "running", "detail" => nil}

    {:ok, _} = Schedules.record("nightly-tests", first, context.opts)
    {:ok, _} = Schedules.record("nightly-tests", second, context.opts)
    {:ok, _} = Schedules.ended("nightly-tests", "S1", %{"ended" => "done"}, context.opts)

    assert Schedules.get("nightly-tests", context.opts)["last_run"] == second

    {:ok, _} = Schedules.ended("nightly-tests", "S2", %{"ended" => "refused"}, context.opts)
    assert Schedules.get("nightly-tests", context.opts)["last_run"]["ended"] == "refused"
  end

  test "removed is gone, and a name nobody has is not found", context do
    {:ok, _put, true} = Schedules.put(fields(context), context.opts)
    assert :ok = Schedules.remove("nightly-tests", context.opts)
    assert Schedules.list(context.opts) == []
    assert {:error, :not_found} = Schedules.remove("nightly-tests", context.opts)
    assert {:error, :not_found} = Schedules.set_enabled("nope", true, context.opts)
  end

  test "the allow list is a layer of rules of its own, named for the schedule", context do
    {:ok, put, true} = Schedules.put(fields(context), context.opts)

    assert [%{action: :allow, layer: :schedule, source: "nightly-tests"} = rule, _] =
             Schedules.rules(put)

    assert Permissions.scope(rule) == "the allow list of the schedule nightly-tests"
  end
end
