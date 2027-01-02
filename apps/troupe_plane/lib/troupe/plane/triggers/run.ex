defmodule Troupe.Plane.Triggers.Run do
  @moduledoc """
  One firing of a trigger: the record a person reads afterwards.

  The stored `state` is only what the plane decided at the moment of firing — `created`
  when a session was made, `skipped` when a cap said no, `failed` when the create itself
  failed. A skipped run says which cap in `reason`, so "why did my label do nothing" is
  answered on the row and not only in the plane's log. While its session lives, what it is
  doing is read from the session's status columns; `Triggers.state_of/2` is where the two
  are combined.

  How it ended is the run's own (#1536), because its session is throwaway by default and
  the sweep erases it: `outcome` in a word (`done`, `failed`, `stopped`, `interrupted`),
  `reason` where it did not end well, `ended_at`, the artifact it published last and that
  version (`artifact_id`, `artifact_version`, `published_at`), and `finish`, the parts of
  the finish its root reported (summary, ran, passed, unverified, needs) where it reported
  one. `actions` counts the calls it made, by server and tool, without anything they carried.
  Written each time the run's session comes to rest, so a run resumed after a review
  says how it ended last; every card and row reads them, which is what keeps a run legible
  once its session is gone.

  `event` is what the provider filter let through and is capped at 16 KiB: the issue key
  and its title, never the whole webhook body, so the run is a record and not a channel.

  `source` is how the firing arrived — one of seven, closed — and `payload_digest` is a
  hash of the event as it came in. The digest is over the whole payload while `event` is
  capped, so two firings can be compared for sameness even where the plane declined to
  keep the larger of them.

  `revision_id` names the trigger document this firing actually used. It is not null and
  it never changes: the trigger row an admin edits is what the *next* firing resolves,
  and a run that pointed at it would have its provenance rewritten by somebody fixing a
  typo six weeks later.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @stored_states ~w(created failed skipped)

  # How a run ended: as its root's turn did, `done` or `failed`; `stopped` where its
  # session was erased or put away before it ended; `interrupted` where the turn was cut
  # off, by a pod restarting it or by no pod holding its session any more.
  @outcomes ~w(done failed stopped interrupted)

  # The parts of a delegation's finish, the shape a run's ending is handed back in.
  @finish_parts ~w(summary ran passed unverified needs)

  # How the firing arrived. Seven, closed, and the same seven the durable `trigger_fired`
  # event carries — a run whose source were a free string would be a column nobody could
  # group by twice running.
  #
  # Not to be confused with the *trigger's* `source` document, which says what is
  # expected to fire it: a trigger written for a cron schedule is still fired by a
  # person's hand from the console, and that run's source is `manual`.
  @sources ~w(schedule webhook integration ci api manual agent)

  # What a caller at the plane's API may say about itself. The other four are vouched for
  # by the door rather than claimed: `schedule` is the scheduler's alone, `manual` the
  # console's, `webhook` the trigger URL's, and `agent` the in-system MCP
  # projection's. A source anybody could claim is a discriminator that discriminates
  # nothing — an executor calling `/rpc` could label its runs `schedule` and disappear
  # into the cron rows.
  @claimable ~w(api ci integration)

  schema "trigger_runs" do
    belongs_to(:trigger, Troupe.Plane.Triggers.Trigger)
    belongs_to(:revision, Troupe.Plane.Triggers.Revision)
    field(:idempotency_key, :string)
    field(:session_id, :string)
    field(:fired_at, :utc_datetime_usec)
    field(:fired_by, :string)
    field(:source, :string)
    field(:event, :map, default: %{})
    field(:payload_digest, :string)
    field(:state, :string, default: "created")
    field(:reason, :string)
    field(:reviewed_by, :string)
    field(:reviewed_at, :utc_datetime_usec)
    field(:outcome, :string)
    field(:ended_at, :utc_datetime_usec)
    field(:artifact_id, :string)
    field(:artifact_version, :integer)
    field(:published_at, :utc_datetime_usec)
    field(:finish, :map)
    # The calls the run's session made, one map per server and tool with how many ended
    # `ok`, `failed`, `refused` and `stopped`, as its pod last counted them.
    field(:actions, {:array, :map})
    # `rerun` or `prompt`, and the session and archive a rerun's run started on a copy of.
    field(:kind, :string)
    field(:started_from_session_id, :string)
    field(:started_from_seq, :integer)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "Every way a firing can arrive."
  @spec sources() :: [String.t()]
  def sources, do: @sources

  @doc "Every word a run's outcome may be."
  @spec outcomes() :: [String.t()]
  def outcomes, do: @outcomes

  @doc "The parts of a finish a run keeps, in the order they are read."
  @spec finish_parts() :: [String.t()]
  def finish_parts, do: @finish_parts

  @doc "The sources a caller holding a credential may name for itself at `/rpc`."
  @spec claimable_sources() :: [String.t()]
  def claimable_sources, do: @claimable

  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(run, attrs) do
    run
    |> cast(attrs, [
      :trigger_id,
      :revision_id,
      :idempotency_key,
      :session_id,
      :fired_at,
      :fired_by,
      :source,
      :event,
      :payload_digest,
      :state,
      :reason,
      :reviewed_by,
      :reviewed_at,
      :outcome,
      :ended_at,
      :artifact_id,
      :artifact_version,
      :published_at,
      :finish,
      :actions,
      :kind,
      :started_from_session_id,
      :started_from_seq
    ])
    |> validate_required([
      :trigger_id,
      :revision_id,
      :idempotency_key,
      :fired_at,
      :state,
      :source
    ])
    |> validate_inclusion(:state, @stored_states)
    |> validate_inclusion(:source, @sources)
    |> validate_inclusion(:outcome, @outcomes)
    |> unique_constraint(:idempotency_key)
  end
end
