defmodule Troupe.Plane.Repo.Migrations.RunRecord do
  @moduledoc """
  A trigger's run keeps its own record, and its session says whose run it is (#1536).

  A run's row gains how it ended: the outcome in a word (`done`, `failed`, `stopped`,
  `interrupted`), when, the artifact it published last and that version, and the finish in
  parts its root reported where it reported one. A run's session is throwaway by default
  now, and every card and row that shows a run reads this rather than the session, which
  the sweep erases.

  A session gains `trigger_id` and `run_id`, the trigger and the run that made it, set once
  when the run makes it. Each goes to null when its trigger is deleted (the runs go with
  it), and the session stays, as it always did.

  A new trigger's lifespan is `throwaway`. The column's default changes and no row does: a
  trigger that exists keeps the lifespan it has, `normal` for every one from before.

  Additive, and a default changed, so a plane from before it ignores the columns and a
  rollback keeps working.
  """

  use Ecto.Migration

  def change do
    alter table(:trigger_runs) do
      add(:outcome, :string)
      add(:ended_at, :utc_datetime_usec)
      add(:artifact_id, :string)
      add(:artifact_version, :integer)
      add(:published_at, :utc_datetime_usec)
      add(:finish, :map)
    end

    create(
      constraint(:trigger_runs, :trigger_runs_outcome_word,
        check: "outcome IS NULL OR outcome IN ('done', 'failed', 'stopped', 'interrupted')"
      )
    )

    alter table(:sessions) do
      add(:trigger_id, references(:triggers, type: :binary_id, on_delete: :nilify_all))
      add(:run_id, references(:trigger_runs, type: :binary_id, on_delete: :nilify_all))
    end

    # What "the runs of this trigger" and a run's session ask by; partial, because nearly
    # every session is no run's.
    create(index(:sessions, [:trigger_id], where: "trigger_id IS NOT NULL"))
    create(index(:sessions, [:run_id], where: "run_id IS NOT NULL"))

    alter table(:triggers) do
      modify(:lifespan, :string,
        null: false,
        default: "throwaway",
        from: {:string, null: false, default: "normal"}
      )
    end
  end
end
