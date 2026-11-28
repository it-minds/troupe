defmodule Troupe.Plane.Repo.Migrations.PlaneQueryIndexes do
  @moduledoc """
  Indexes for the queries the plane runs per request, per webhook or per firing, which
  until now read their whole table (#1275):

  - `usage_records(occurred_at)`: the deployment's spend this month, read on every session
    create, and reconciliation's request ids in a window. The two indexes there lead with
    the team and the person, and neither query names one.
  - `audit_events(action)`: whether an administrator settled an identity pair, and the
    agreements and refusals of one, asked on SCIM pushes and sign-ins.
  - sessions by repository and pull request: the session a review webhook is about, by
    the lowered owner and name and the pull request's number, exactly as the query asks.
  - trigger runs by repository and issue: every run on one issue, asked once per issue a
    sweep or an issue webhook considers.
  - trigger runs still waiting for their session: the pending half of the fix loop's
    repository cap, counted under a lock every firing on a repository takes, and the
    sweep of runs whose session never started. Partial, because a run keeps `created`
    after its session ends and nearly every row is one.

  Built concurrently, so a deployment's writes go on while they build, and each only where
  it is missing, so a database that already has one is left as it is. Additive: a plane
  from before it reads and writes as it did, and `helm rollback` keeps working; dropping
  the indexes is the down.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    for index <- indexes(), do: create_if_not_exists(index)
  end

  def down do
    for index <- indexes(), do: drop_if_exists(index)
  end

  defp indexes do
    [
      index(:usage_records, [:occurred_at], concurrently: true),
      index(:audit_events, [:action], concurrently: true),
      index(
        :sessions,
        [
          "lower(repository->>'owner')",
          "lower(repository->>'name')",
          "(github->'pull_request'->>'number')"
        ],
        name: :sessions_pull_request_index,
        concurrently: true
      ),
      index(
        :trigger_runs,
        ["lower(event->>'repository')", "(event->'issue'->>'number')"],
        name: :trigger_runs_issue_index,
        concurrently: true
      ),
      index(:trigger_runs, [:updated_at],
        where: "state = 'created' AND session_id IS NULL",
        name: :trigger_runs_pending_index,
        concurrently: true
      )
    ]
  end
end
