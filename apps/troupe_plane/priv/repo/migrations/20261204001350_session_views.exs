defmodule Troupe.Plane.Repo.Migrations.SessionViews do
  @moduledoc """
  A session's views (#1350): the page an MCP server's `ui://` resource gave a tool call,
  or an artifact published from the session with the bridge's manifest, each bound to its
  session and gone with it.

  `session_views.files`: a server's view's document and the scripts taken out of it, as
  text; empty for an artifact's, whose files are the artifact's. `connect_domains`: the
  origins the resource declared, added to the view's `connect-src`.

  Additive: a new table, nothing that was there changes.
  """

  use Ecto.Migration

  def change do
    create table(:session_views, primary_key: false) do
      add(:id, :string, primary_key: true)
      add(:session_id, references(:sessions, type: :string, on_delete: :delete_all), null: false)
      add(:kind, :string, null: false)
      add(:server, :string)
      add(:tool, :string)
      add(:call_id, :string)
      add(:uri, :text)
      add(:title, :string)
      add(:files, {:array, :map}, null: false, default: [])
      add(:connect_domains, {:array, :string}, null: false, default: [])
      add(:blocked, {:array, :map}, null: false, default: [])
      add(:artifact_id, references(:artifacts, type: :string, on_delete: :delete_all))
      add(:artifact_version, :integer)

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(index(:session_views, [:session_id]))
    create(index(:session_views, [:artifact_id]))
  end
end
