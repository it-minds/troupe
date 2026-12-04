defmodule Troupe.Plane.Triggers.Cron do
  @moduledoc """
  A trigger's cron, read by `Troupe.Protocol.Cron`: five fields in UTC, the one reading a
  plane's triggers and a computer's own schedules share.
  """

  @type t :: Troupe.Protocol.Cron.t()

  defdelegate parse(expression), to: Troupe.Protocol.Cron
  defdelegate matches?(cron, at), to: Troupe.Protocol.Cron
  defdelegate previous(cron, now), to: Troupe.Protocol.Cron
  defdelegate next(cron, now), to: Troupe.Protocol.Cron
end
