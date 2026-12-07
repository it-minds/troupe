defmodule Troupe.Plane.Repo.Migrations.ArtifactStates do
  @moduledoc """
  An artifact's shared state document (#1489): one per artifact, beside its versions, that
  its page saves and everyone who opens it reads.

  `artifact_states` is one row per artifact that has one: the document as JSON text, its
  `version` (1 for the first save, one more for each), who saved it last and when. A
  republish changes nothing here; removing the artifact removes the row.

  Additive: a new table, nothing that was there changes.
  """

  use Ecto.Migration

  def change do
    create table(:artifact_states, primary_key: false) do
      add(:artifact_id, references(:artifacts, type: :string, on_delete: :delete_all),
        primary_key: true
      )

      add(:document, :text, null: false)
      add(:bytes, :integer, null: false)
      add(:version, :integer, null: false)
      add(:updated_by, :string, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end
  end
end
