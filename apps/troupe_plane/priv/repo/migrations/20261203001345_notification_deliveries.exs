defmodule Troupe.Plane.Repo.Migrations.NotificationDeliveries do
  @moduledoc """
  What became of each notification the plane sent (#1345): one row per occurrence of an
  event, person and channel instance, with how many attempts it took, the last error, and
  where it ended: `pending` while the plane is still trying, then `delivered`,
  `undelivered` or `gone`. `key` names the occurrence and stays the same across retries and
  across a pod saying it twice, so the unique index is what keeps a person from being told
  one thing twice on one channel.

  Additive. `notification_preferences.kind` is left as it is and now holds a channel
  instance's name; the two there were, `app` and `push`, are the two built-in instances, so
  every row already kept means what it meant. A person's deliveries go with them.
  """

  use Ecto.Migration

  def change do
    create table(:notification_deliveries, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false)
      add(:key, :string, null: false)
      add(:event, :string, null: false)
      add(:instance, :string, null: false)
      add(:session_id, :string)
      add(:team, :string)
      add(:payload, :map, null: false, default: %{})
      add(:state, :string, null: false, default: "pending")
      add(:attempts, :integer, null: false, default: 0)
      add(:last_error, :text)
      add(:delivered_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:notification_deliveries, [:key, :user_id, :instance]))
    create(index(:notification_deliveries, [:user_id, :instance, :inserted_at]))
  end
end
