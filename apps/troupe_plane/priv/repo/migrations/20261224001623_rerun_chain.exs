defmodule Troupe.Plane.Repo.Migrations.RerunChain do
  @moduledoc """
  A rerun's runs form a chain: each starts on a copy of the files the last published version
  left (#1623). `trigger_proposals` gains the head of the chain, the session and archive seq
  the next run starts from, and the name a `Trigger` a repository holds is linked by, so its
  row may wait with no trigger. `trigger_runs` gains the run's kind and where it started.

  No foreign key on the session ids: the record outlives the sessions. No row is changed.
  Rolled back, the rows with no trigger go before `trigger_id` is required again.
  """

  use Ecto.Migration

  def up do
    execute("ALTER TABLE trigger_proposals ALTER COLUMN trigger_id DROP NOT NULL")

    alter table(:trigger_proposals) do
      add(:name, :string)
      add(:head_session_id, :string)
      add(:head_seq, :integer)
      add(:head_published_at, :utc_datetime_usec)
    end

    create(
      index(:trigger_proposals, [:head_session_id], where: "head_session_id IS NOT NULL")
    )

    create(
      unique_index(:trigger_proposals, [:team_id, :name],
        where: "trigger_id IS NULL",
        name: :trigger_proposals_waiting_name
      )
    )

    alter table(:trigger_runs) do
      add(:kind, :string)
      add(:started_from_session_id, :string)
      add(:started_from_seq, :integer)
    end
  end

  def down do
    alter table(:trigger_runs) do
      remove(:kind)
      remove(:started_from_session_id)
      remove(:started_from_seq)
    end

    drop(index(:trigger_proposals, [:team_id, :name], name: :trigger_proposals_waiting_name))
    drop(index(:trigger_proposals, [:head_session_id]))

    execute("DELETE FROM trigger_proposals WHERE trigger_id IS NULL")
    execute("ALTER TABLE trigger_proposals ALTER COLUMN trigger_id SET NOT NULL")

    alter table(:trigger_proposals) do
      remove(:name)
      remove(:head_session_id)
      remove(:head_seq)
      remove(:head_published_at)
    end
  end
end
