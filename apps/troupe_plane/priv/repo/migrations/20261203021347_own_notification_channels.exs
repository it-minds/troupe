defmodule Troupe.Plane.Repo.Migrations.OwnNotificationChannels do
  @moduledoc """
  A person's own webhook channels, and a name for each of their Web Push browsers (#1347).

  `notification_channels.user_id`: the person a channel is theirs alone, `null` for an
  administrator's, the organisation's or a team's. A person's go with them.

  `push_subscriptions.name`: what the person calls one of their browsers, `null` until they
  name it.

  Additive: two columns that may be empty and an index; nothing that was there changes.
  """

  use Ecto.Migration

  def change do
    alter table(:notification_channels) do
      add(:user_id, references(:users, type: :binary_id, on_delete: :delete_all))
    end

    create(index(:notification_channels, [:user_id]))

    alter table(:push_subscriptions) do
      add(:name, :string)
    end
  end
end
