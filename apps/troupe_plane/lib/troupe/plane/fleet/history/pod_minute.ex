defmodule Troupe.Plane.Fleet.History.PodMinute do
  @moduledoc """
  One minute of one pod (`Troupe.Plane.Fleet.History`): its sessions and turns, and its
  memory, CPU and disk as its heartbeats said, each the most seen in the minute. Memory and
  CPU are empty for a pod whose cgroup did not say.
  """

  use Ecto.Schema

  @primary_key false

  schema "fleet_pod_minutes" do
    field(:profile, :string)
    field(:pod, :string)
    field(:minute, :utc_datetime)
    field(:sessions, :integer, default: 0)
    field(:turns, :integer, default: 0)
    field(:memory_bytes, :integer)
    field(:cpu_millicores, :integer)
    field(:disk_used_bytes, :integer)
  end

  @type t :: %__MODULE__{}
end
