defmodule Troupe.SchedulesCommandTest do
  @moduledoc """
  The schedules on this computer in the terminal (root #1282): `/schedules` lists them from
  this machine's daemon, each with whether it is on and when it runs next, where it works,
  what it may do unasked, what a run may spend, and how its last run ended, with the line
  that says a schedule fires only while the daemon is up where it does not start at login;
  `/schedules NAME` opens the session of NAME's last run. `troupe schedule` puts, switches,
  runs and removes one, and a session a schedule started says so in the session list.
  """

  use ExUnit.Case, async: false

  import Troupe.TestHelpers
  import Troupe.TUIHelpers

  alias Troupe.CLI
  alias Troupe.CLI.Schedule
  alias Troupe.Schedules
  alias Troupe.UI.TUI.View

  setup do
    on_exit(fn -> File.rm(Schedules.path()) end)
    :ok
  end

  defp say(pid, line) do
    paste(pid, line)
    press(pid, "enter")
  end

  defp noticed?(pid, text), do: Enum.any?(user_state(pid).model.notices, &(&1 =~ text))

  test "/schedules lists each with its last run, and opens that run's session" do
    {here, :fake, _ws} = start_session!()
    {ran, :fake, ran_ws} = start_session!()

    {:ok, _put, true} =
      Schedules.put(%{
        "name" => "nightly",
        "cron" => "0 2 * * *",
        "workspace" => ran_ws,
        "prompt" => "run the tests",
        "allow" => ["shell(mix test)"]
      })

    run = %{
      "at" => "2026-12-03T02:00:00Z",
      "session_id" => ran,
      "ended" => "refused",
      "detail" => "an approval was refused, with nobody to ask"
    }

    {:ok, _} = Schedules.record("nightly", run)

    {pid, session} = start_tui(here)
    eventually(fn -> user_state(pid).commands != [] end)

    say(pid, "/schedules")
    eventually(fn -> user_state(pid).focus == :schedules end)

    eventually(fn -> screen_text(pid, session) =~ "nightly: on, 0 2 * * * (UTC), next " end)
    text = screen_text(pid, session)
    assert text =~ "allows shell(mix test); $1.00 and 40 turns a run"
    assert text =~ "last run 2026-12-03 02:00 UTC: refused, an approval was refused"
    assert text =~ "runs only while the daemon is up: turn on start at login"

    # Enter opens the session of the chosen schedule's last run.
    press(pid, "enter")
    eventually(fn -> user_state(pid).session_id == ran end)
    assert user_state(pid).focus == :command

    say(pid, "/schedules nightly")
    eventually(fn -> noticed?(pid, "already in this session") end)

    say(pid, "/schedules nobody")
    eventually(fn -> noticed?(pid, "no schedule named nobody; /schedules lists them") end)
  end

  test "troupe schedule puts, lists, switches, runs and removes one through the daemon" do
    ws = tmp_workspace()
    said = fn -> Process.get(:said, []) |> Enum.reverse() end
    say = fn line -> Process.put(:said, [line | Process.get(:said, [])]) end

    {:ok, %{mode: :schedule, schedule: add}} =
      CLI.parse(
        ~w(schedule add weekly --cron) ++
          [
            "0 7 * * 1",
            "--prompt",
            "say what changed",
            "--workspace",
            ws,
            "--allow",
            "web_fetch",
            "--budget",
            "2.50"
          ]
      )

    assert Schedule.run(add, say) == 0
    assert [made] = said.()
    assert made =~ "weekly is on; it runs next at "

    assert %{"budget_micros" => 2_500_000, "allow" => ["web_fetch"], "workspace" => ^ws} =
             Schedules.get("weekly")

    {:ok, %{schedule: off}} = CLI.parse(~w(schedule off weekly))
    assert Schedule.run(off, say) == 0
    assert List.last(said.()) == "weekly is off"

    {:ok, %{schedule: list}} = CLI.parse(~w(schedule list))
    assert Schedule.run(list, say) == 0
    assert Enum.any?(said.(), &(&1 == "weekly: off, 0 7 * * 1 (UTC)"))

    {:ok, %{schedule: bad}} =
      CLI.parse(~w(schedule add weekly --cron) ++ ["0 25 * * *", "--prompt", "x"])

    assert Schedule.run(bad, say) == 1

    assert List.last(said.()) =~
             "troupe schedule: weekly was not put: \"0 25 * * *\" is not a schedule: hour"

    {:ok, %{schedule: remove}} = CLI.parse(~w(schedule remove weekly))
    assert Schedule.run(remove, say) == 0
    assert Schedules.get("weekly") == nil

    assert {:error, "usage: troupe schedule" <> _} = CLI.parse(~w(schedule frobnicate weekly))

    assert {:error, "troupe schedule add weekly needs --cron" <> _} =
             CLI.parse(~w(schedule add weekly --prompt x))
  end

  test "a session a schedule started says so in the session list" do
    entry = %{
      kind: "local",
      sync: nil,
      lifespan: "normal",
      erases_at: nil,
      sensitive: nil,
      schedule: "nightly"
    }

    assert View.kept(entry) == "on a schedule: nightly"
    assert View.kept(%{entry | schedule: nil}) == ""
  end
end
