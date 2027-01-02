defmodule Troupe.Plane.Repo.Migrations.RunActions do
  use Ecto.Migration

  # The calls a run's session made, counted by server and tool and by how each ended, as its
  # pod last reported them. Null on a run from before, and on one whose pod says none.
  def change do
    alter table(:trigger_runs) do
      add(:actions, {:array, :map})
    end
  end
end
