defmodule Troupe.Plane.Repo.Migrations.ChannelContent do
  use Ecto.Migration

  # An agent's posts to a channel (#1682): the administrator's two marks on a channel, and a
  # row for every post, written before it is sent, by which one call posts at most once and
  # a day's posts are counted. The row holds no text, title or URL.
  def change do
    alter table(:notification_channels) do
      add(:accepts_content, :boolean, null: false, default: false)
      add(:accepts_sensitive, :boolean, null: false, default: false)
    end

    create table(:channel_posts, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:subject, :string, null: false)
      # No foreign key: a laptop's session is not the plane's.
      add(:session_id, :string, null: false)
      add(:call_id, :string, null: false)
      add(:channel, :string, null: false)
      add(:bytes, :integer, null: false)
      add(:outcome, :string, null: false)
      add(:reason, :string)
      add(:via, :string, null: false)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:channel_posts, [:subject, :session_id, :call_id]))
    create(index(:channel_posts, [:subject, :inserted_at]))
  end
end
