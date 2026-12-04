defmodule Troupe.Plane.Repo.Migrations.FleetHistory do
  @moduledoc """
  The plane's record of how each profile's pods were used: a row a profile a minute
  (`fleet_minutes`) and a row a pod a minute (`fleet_pod_minutes`), kept for the days the
  setting `fleet_history_days` says and deleted past them by an hourly pass. What the
  scaler decided and what people waited for are columns of the profile's minute rather
  than a table of their own, since each is counted in the minute it happened. No person,
  session or team is in either: a profile's name, a pod's name and numbers.

  And a worker's memory and CPU, as its last heartbeat said, on its row.

  Every table and column is new and nothing that was there changes, so a plane rolled back
  to before them runs as it did and records nothing.
  """

  use Ecto.Migration

  def change do
    create table(:fleet_minutes, primary_key: false) do
      add(:profile, :string, null: false)
      add(:minute, :utc_datetime, null: false)
      add(:pods, :smallint, null: false, default: 0)
      add(:wanted, :smallint)
      add(:capacity, :integer, null: false, default: 0)
      add(:active, :integer, null: false, default: 0)
      add(:pending, :integer, null: false, default: 0)
      add(:turns, :integer, null: false, default: 0)
      add(:ceiling, :integer)
      add(:per_pod, :smallint)
      add(:warm, :smallint)
      add(:scale_ups, :smallint, null: false, default: 0)
      add(:scale_downs, :smallint, null: false, default: 0)
      add(:starts, :integer, null: false, default: 0)
      add(:start_ms, :bigint, null: false, default: 0)
      add(:start_ms_max, :integer, null: false, default: 0)
      add(:waits, :integer, null: false, default: 0)
      add(:wait_ms, :bigint, null: false, default: 0)
      add(:wait_ms_max, :integer, null: false, default: 0)
      add(:refused, :integer, null: false, default: 0)
    end

    create(unique_index(:fleet_minutes, [:profile, :minute]))
    create(index(:fleet_minutes, [:minute]))

    create table(:fleet_pod_minutes, primary_key: false) do
      add(:profile, :string, null: false)
      add(:pod, :string, null: false)
      add(:minute, :utc_datetime, null: false)
      add(:sessions, :smallint, null: false, default: 0)
      add(:turns, :smallint, null: false, default: 0)
      add(:memory_bytes, :bigint)
      add(:cpu_millicores, :integer)
      add(:disk_used_bytes, :bigint)
    end

    create(unique_index(:fleet_pod_minutes, [:profile, :minute, :pod]))
    create(index(:fleet_pod_minutes, [:minute]))

    alter table(:workers) do
      add(:memory_bytes, :bigint)
      add(:cpu_millicores, :integer)
    end
  end
end
