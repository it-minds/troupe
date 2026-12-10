defmodule Troupe.Plane.Repo.Migrations.Feedback do
  @moduledoc """
  Feedback: what a person sent from their app, general or about a session they were in,
  and what an administrator made of it. A row keeps the person's words, the facts their
  client filled in, where it stands (`new`, `read`, `raised`, `closed`), the issue address
  an administrator pasted back and who handled it when.

  The session is named by its id and the turn it was sent from, with no reference to the
  sessions table: erasing the session leaves the row, as a run's record outlives its
  session. A person or a team that goes leaves the row too, without its name. The table is
  new and nothing else reads it, so a plane rolled back to before it runs as it did.
  """

  use Ecto.Migration

  def change do
    create table(:feedback, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:team_id, references(:teams, type: :binary_id, on_delete: :nilify_all))
      add(:user_id, references(:users, type: :binary_id, on_delete: :nilify_all))
      add(:subject, :string, null: false)
      add(:kind, :string, null: false)
      add(:session_id, :string)
      add(:seq, :bigint)
      add(:text, :text, null: false)
      add(:facts, :map, null: false, default: %{})
      add(:state, :string, null: false, default: "new")
      add(:issue_url, :string)
      add(:handled_by, :string)
      add(:handled_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:feedback, [:team_id, :inserted_at]))
    create(index(:feedback, [:inserted_at]))
  end
end
