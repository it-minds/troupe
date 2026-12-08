defmodule Troupe.Plane.Repo.Migrations.UsageRepricedAt do
  @moduledoc """
  When an unpriced call took the gateway's later figure (#1466): null for a row priced when
  it was recorded, the instant the reconcile wrote the gateway's spend-log cost onto it
  otherwise, so a repriced row is never mistaken for one the pod priced.
  """

  use Ecto.Migration

  def change do
    alter table(:usage_records) do
      add(:repriced_at, :utc_datetime_usec)
    end
  end
end
