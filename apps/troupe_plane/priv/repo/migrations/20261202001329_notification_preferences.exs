defmodule Troupe.Plane.Repo.Migrations.NotificationPreferences do
  @moduledoc """
  What each person chose to be told about, and where (#1329): one row per choice, an
  event by a kind of channel, on or off. A person with no row for a pair is told, which
  is how everybody stood before the table, so a plane from before it and one rolled back
  to it tell exactly as they did. A person's rows go with them.
  """

  use Ecto.Migration

  def change do
    create table(:notification_preferences, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false)
      add(:event, :string, null: false)
      add(:kind, :string, null: false)
      add(:enabled, :boolean, null: false)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:notification_preferences, [:user_id, :event, :kind]))
  end
end
