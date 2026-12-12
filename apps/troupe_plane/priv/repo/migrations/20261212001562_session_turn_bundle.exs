defmodule Troupe.Plane.Repo.Migrations.SessionTurnBundle do
  @moduledoc """
  The configuration bundle a session's last turn ran with (#1562), kept on its row: the
  version and hash the pod said as the turn began (`turn_bundle_version`,
  `turn_bundle_hash`) and when (`turn_bundle_at`). Moved on by the session's next turn,
  never a history; null for a session that has had no turn on a pod, which is every row
  there is now.

  Three nullable columns and nothing that was there changes, so a plane rolled back to
  before them runs as it did.
  """

  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add(:turn_bundle_version, :integer)
      add(:turn_bundle_hash, :string)
      add(:turn_bundle_at, :utc_datetime_usec)
    end
  end
end
