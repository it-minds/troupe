defmodule Troupe.Plane.Repo.Migrations.NotificationChannels do
  @moduledoc """
  The webhook channel instances an administrator configures (#1346), and the handle a
  person gives each one.

  `notification_channels`: one row per instance, by a name unique on the plane, which is
  what a person's choice names in `notification_preferences.kind`. The URL it posts to; a
  preset's name or a template of its own; the team it belongs to, or none for the
  organisation; whether a person who chose nothing is told on it; `gone` once its URL
  answered 404 or 410 to every attempt; the version of its signing key in OpenBao
  transit, which is never here; and the generation of the resource a gitops plane read it
  from. A team's instances go with the team.

  `notification_handles`: what a person put in `{{handle}}` for one instance, one row per
  person and instance; a person's go with them.

  Additive: nothing that was there changes.
  """

  use Ecto.Migration

  def change do
    create table(:notification_channels, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:name, :string, null: false)
      add(:url, :text)
      add(:preset, :string)
      add(:template, :text)
      add(:team_id, references(:teams, type: :binary_id, on_delete: :delete_all))
      add(:default_on, :boolean, null: false, default: false)
      add(:state, :string, null: false, default: "ok")
      add(:gone_reason, :text)
      add(:gone_at, :utc_datetime_usec)
      add(:key_version, :integer)
      add(:key_rotated_at, :utc_datetime_usec)
      add(:key_rotated_by, :string)
      add(:resource_generation, :bigint)
      add(:created_by, :string)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:notification_channels, [:name]))
    create(index(:notification_channels, [:team_id]))

    create table(:notification_handles, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false)
      add(:instance, :string, null: false)
      add(:handle, :string, null: false)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:notification_handles, [:user_id, :instance]))
  end
end
