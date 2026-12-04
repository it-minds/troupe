defmodule Troupe.Plane.Fleet.History.Minute do
  @moduledoc """
  One minute of one profile (`Troupe.Plane.Fleet.History`): its pods, the places they had,
  its sessions running, waiting and with a turn running, and its ceiling, each the most seen
  in the minute; what the scaler asked for and from what; and what happened in it, counted.
  """

  use Ecto.Schema

  @primary_key false

  schema "fleet_minutes" do
    field(:profile, :string)
    field(:minute, :utc_datetime)
    field(:pods, :integer, default: 0)
    field(:wanted, :integer)
    field(:capacity, :integer, default: 0)
    field(:active, :integer, default: 0)
    field(:pending, :integer, default: 0)
    field(:turns, :integer, default: 0)
    field(:ceiling, :integer)
    field(:per_pod, :integer)
    field(:warm, :integer)
    field(:scale_ups, :integer, default: 0)
    field(:scale_downs, :integer, default: 0)
    field(:starts, :integer, default: 0)
    field(:start_ms, :integer, default: 0)
    field(:start_ms_max, :integer, default: 0)
    field(:waits, :integer, default: 0)
    field(:wait_ms, :integer, default: 0)
    field(:wait_ms_max, :integer, default: 0)
    field(:refused, :integer, default: 0)
  end

  @type t :: %__MODULE__{}
end
