defmodule Troupe.Protocol.CronTest do
  @moduledoc """
  One reading of five-field cron in UTC for every schedule: a plane's triggers and the
  schedules on a person's computer (#1282). A minute matches or not, the next one is found
  from a given time, and an expression that is not one is refused with its field named.
  """

  use ExUnit.Case, async: true

  alias Troupe.Protocol.Cron

  test "five fields, and the next minute from a given time, in UTC" do
    {:ok, weekdays} = Cron.parse("0 7 * * 1-5")

    # Friday 2026-12-04 07:00 has passed at 07:00:30: the next is Monday's.
    assert Cron.next(weekdays, ~U[2026-12-04 07:00:30Z]) == ~U[2026-12-07 07:00:00Z]
    assert Cron.next(weekdays, ~U[2026-12-04 06:59:59Z]) == ~U[2026-12-04 07:00:00Z]
    assert Cron.matches?(weekdays, ~U[2026-12-07 07:00:00Z])
    refute Cron.matches?(weekdays, ~U[2026-12-05 07:00:00Z])

    {:ok, every_quarter} = Cron.parse("*/15 * * * *")
    assert Cron.next(every_quarter, ~U[2026-12-04 10:14:00Z]) == ~U[2026-12-04 10:15:00Z]
  end

  test "an expression that is not one is refused, its field named" do
    assert {:error, "expected five fields, got 4"} = Cron.parse("0 7 * *")
    assert {:error, "minute: 61 is outside 0..59"} = Cron.parse("61 7 * * *")
    assert {:error, "hour: " <> _} = Cron.parse("0 24 * * *")
    assert {:error, "dow: " <> _} = Cron.parse("0 7 * * mon")
    assert {:error, _} = Cron.parse(nil)
  end
end
