defmodule Troupe.Plane.Repo.Migrations.News do
  @moduledoc """
  Platform news: what an administrator tells everybody in the organisation, and who has
  read it. A message has a time it shows from and, where one is set, a time it is retired
  at; a dismissal is one person saying they have read one message, kept here so it stays
  read on their other machines. Both tables are new and nothing else reads them, so a
  plane rolled back to before them runs as it did. A dismissal goes with its message and
  with its person.
  """

  use Ecto.Migration

  def change do
    create table(:news, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:title, :string, null: false)
      add(:body, :text, null: false, default: "")
      add(:tone, :string, null: false, default: "info")
      add(:show_from, :utc_datetime_usec, null: false)
      add(:retire_at, :utc_datetime_usec)
      add(:created_by, :string, null: false)
      add(:updated_by, :string, null: false)

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:news, [:show_from]))

    create table(:news_dismissals, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:news_id, references(:news, type: :binary_id, on_delete: :delete_all), null: false)
      add(:user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false)

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(unique_index(:news_dismissals, [:user_id, :news_id]))
    create(index(:news_dismissals, [:news_id]))
  end
end
