defmodule Troupe.Plane.Repo.Migrations.TriggerConnections do
  @moduledoc """
  The connections a trigger's runs may use, the owner's yes to them, and whose alone a run
  that names one is.

  `connections` on a trigger and on its revision holds server names only; the yes is the
  trigger's, tied to the hash of the document it was said to; `sessions.private_to` is the
  one person a run that names a connection is open to.
  """

  use Ecto.Migration

  def change do
    alter table(:triggers) do
      add(:connections, {:array, :string}, null: false, default: [])
      add(:connections_yes, :map)
    end

    alter table(:trigger_revisions) do
      add(:connections, {:array, :string}, null: false, default: [])
    end

    alter table(:sessions) do
      add(:private_to, :string)
    end
  end
end
