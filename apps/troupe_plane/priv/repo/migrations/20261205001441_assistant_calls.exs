defmodule Troupe.Plane.Repo.Migrations.AssistantCalls do
  @moduledoc """
  Every call the plane makes to a model of its own (`Troupe.Plane.Assistant`): what it was
  for, which model answered, its tokens, what the gateway said it cost and whether anybody
  did, the gateway's request id, who asked, how long it took and how it ended.

  Its own table and not `usage_records`: a plane call is no team's and no person's spend,
  and no budget counts it. `actor` is the asking subject, or `plane` for a call nobody
  asked for. No session id and nothing a model was handed or said is in it.

  New and nothing that was there changes, so a plane rolled back to before it runs as it
  did; the rows are removed past thirteen months by an hourly pass.
  """

  use Ecto.Migration

  def change do
    create table(:assistant_calls, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:purpose, :string, null: false)
      add(:model, :string)
      add(:input_tokens, :integer, null: false, default: 0)
      add(:output_tokens, :integer, null: false, default: 0)
      add(:cost_micros, :bigint, null: false, default: 0)
      add(:priced, :boolean, null: false, default: false)
      add(:request_id, :string)
      add(:actor, :string, null: false)
      add(:duration_ms, :integer, null: false, default: 0)
      add(:outcome, :string, null: false)
      add(:occurred_at, :utc_datetime_usec, null: false)
    end

    create(index(:assistant_calls, [:occurred_at]))
    create(index(:assistant_calls, [:purpose, :occurred_at]))
  end
end
