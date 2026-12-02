defmodule Troupe.Plane.Repo.Migrations.PushSubscriptions do
  @moduledoc """
  Where a person's browsers take Web Push (#1315): one row per subscription, the push
  service's endpoint and the browser's two keys, `p256dh` and `auth`, which a message is
  encrypted for. A browser has one endpoint, so the endpoint is unique: a second person
  subscribing in the same browser takes it over. A person's rows go with them, and a row
  whose push service answers 404 or 410 is removed when it does.
  """

  use Ecto.Migration

  def change do
    create table(:push_subscriptions, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false)
      add(:endpoint, :text, null: false)
      add(:p256dh, :string, null: false)
      add(:auth, :string, null: false)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:push_subscriptions, [:endpoint]))
    create(index(:push_subscriptions, [:user_id]))
  end
end
