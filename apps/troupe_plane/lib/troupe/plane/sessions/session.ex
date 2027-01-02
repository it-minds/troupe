defmodule Troupe.Plane.Sessions.Session do
  @moduledoc """
  The plane's row for a session: metadata, never content.

  Everything here is something a listing or a placement decision needs. What was said,
  what was read, what was written — none of it crosses into this database, and a done
  item proves it by looking for a marker string in a dump.

  `epoch` is the one field with teeth. It is minted here and nowhere else, it appears in
  the object keys of every segment written under it, and a seal report from an older
  epoch is rejected. That is what stops a pod presumed lost from appending to a session
  that has moved on.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  @foreign_key_type :binary_id

  # `pending` is a session that exists and has no worker yet: the profile is full but
  # growing, and the plane has asked for another. It is not a failure and not a queue
  # entry — it is the session, waiting for the room somebody is already bringing up.
  # `erasure_pending` is a session somebody erased whose key the plane has not yet
  # destroyed: nothing seals, keys, signs, reads, wakes or mints for it, and it is not
  # called erased until the one step that makes an erasure final has happened (Decisions
  # 756 and 811).
  @states ~w(pending active dormant read_only erasure_pending erased)
  # Whose session it is, which decides where it can run. A team session is placed on a
  # pod of a profile; a private one runs on its owner's machine and is never placed at
  # all. Not the same question as `visibility`, which is who else may see it.
  @kinds ~w(team private)
  @visibilities ~w(private team)
  # How long it lasts, which is neither of those: a team, only-me or private session can
  # each be any of the three.
  @lifespans Troupe.Protocol.Lifespan.words()
  # What the worker reports the session is doing. `state` above is the plane's word on
  # whether a tree exists; `status` is the worker's on what the tree is up to.
  @statuses ~w(idle thinking acting waiting done interrupted)
  @origins ~w(user trigger a2a agent)
  # Why somebody forked. The same three the child's `session_forked` carries — one list,
  # asserted in both places, because a row that disagreed with the log would be a lineage
  # view telling a different story from a replay.
  @fork_reasons ~w(attempt branch import rerun)

  schema "sessions" do
    belongs_to(:owner, Troupe.Plane.Identity.User)
    field(:owner_subject, :string)
    belongs_to(:team, Troupe.Plane.Identity.Team)
    field(:profile, :string)
    field(:kind, :string, default: "team")
    field(:visibility, :string, default: "private")
    # The one person a run that used their connection belongs to: they alone see it and
    # nothing shares it. Set by the plane when the session is made, never by a caller.
    field(:private_to, :string)
    field(:state, :string, default: "active")

    field(:epoch, :integer, default: 1)
    belongs_to(:worker, Troupe.Plane.Fleet.Worker)
    # The machine that last sealed a private session. A name the person chose, not an
    # identifier we can check, which is all a conflict display needs it to be.
    field(:device, :string)
    # How many keys a private session has been sealed under: one, and one more each time
    # an invitation to it is taken back. `rekey_due` says one was taken back and its
    # owner's machine has not yet sealed under the next.
    field(:key_version, :integer, default: 1)
    field(:rekey_due, :boolean, default: false)

    field(:title, :string)
    # The agent the session was created as, or last switched to: what its row says it runs
    # as, and what a session that waited for a place starts as. Nil where none was named
    # and the profile's default ran.
    field(:agent, :string)
    field(:workspace_source, :map)
    # The GitHub repository the session clones on its first activation, `{owner, name,
    # ref}`, checked against the plane's App when the session was created. What a pod may
    # ask a token for is read from here, never from the pod.
    field(:repository, :map)
    # What the session did there (`Troupe.Plane.GitHub.record/3`): its starting commit, its
    # branch, its last commit, its draft pull request and the CI rounds on it. Metadata the
    # pod reports, never anything the session wrote.
    field(:github, :map)
    # Every repository the session holds, the one it was created on first and each one its
    # owner attached since: `{owner, name, ref, path, github, attached_by, attached_at}`,
    # `path` its directory in the workspace (`.` for one cloned at the root) and `github`
    # what the session did there. `repository` and `github` above are the first entry's,
    # written with it, for a client and a pod from before the list (`repositories/1`).
    field(:repositories, {:array, :map}, default: [])
    field(:bundle_version, :integer)
    # The channel `bundle_version` is a version of, so a pin names one document.
    field(:bundle_channel, :string)
    # A raise to the channel's current version its owner asked for and no pod has taken
    # yet: the version, and who asked. Cleared when a pod starts the session on it.
    field(:bundle_raise_to, :integer)
    field(:bundle_raise_by, :string)
    # The bundle the session's last turn on a pod ran with, as the pod said it when the turn
    # began, and when: moved on by its next turn, never a history
    # (`Troupe.Plane.Sessions.Toolkit`). Null for a session that has had no turn on a pod.
    field(:turn_bundle_version, :integer)
    field(:turn_bundle_hash, :string)
    field(:turn_bundle_at, :utc_datetime_usec)
    # How long it lasts: `throwaway` is erased by the plane's sweep a set time after it last
    # worked, asleep with nothing waiting (`Troupe.Plane.Sessions.Lifespan`); `normal` is
    # cleared away only by its owner or an administrator; `persistent` is never cleared away
    # by any sweep, and sleeps as any session does. Its owner's alone to change.
    field(:lifespan, :string, default: "normal")
    # Since when the session is sensitive, and by what: the tool whose call matched its
    # profile's `sensitive.markedBy`, or `person:<subject>` for a mark by hand. Null while it
    # is not; written once and never cleared (`Troupe.Plane.Sessions.Sensitive`).
    field(:sensitive_at, :utc_datetime_usec)
    field(:sensitive_by, :string)
    field(:pinned, :boolean, default: false)
    field(:pinned_by, :string)
    field(:pinned_at, :utc_datetime_usec)
    # Out of the session list for everyone who sees it, by its owner; kept whole, and back
    # in the list once unarchived. Independent of `state`: an archived session still opens.
    field(:archived, :boolean, default: false)
    field(:archived_by, :string)
    field(:archived_at, :utc_datetime_usec)

    field(:last_active_at, :utc_datetime_usec)
    field(:last_seq, :integer, default: 0)
    field(:head_hash, :string)
    field(:object_bytes, :integer, default: 0)
    field(:workspace_bytes, :integer, default: 0)
    # The latest checkpoint the session's sealer reported sealed: where a reader of it may
    # start. Nil for a session that never compacted, or reported before it was kept.
    field(:checkpoint_seq, :integer)

    # Lifecycle the worker reports, so a queue can be listed without reading a log.
    field(:status, :string, default: "idle")
    field(:done_reason, :string)
    # Why the harness stopped the root's last turn, until another starts: `turn_ended`'s
    # reason, `tool_failures` or `agent_failed`. The root is at rest after either, and
    # `status` alone reads it as a turn that did its work (Decision 750).
    field(:failed_reason, :string)
    # Why its pods could not wake it, while they cannot: the last failure's `class` and
    # `message` as the pod said them, `attempts` in a row, `last_at`, and `next_at`, before
    # which nothing tries again. Null once it woke.
    field(:activation_error, :map)
    field(:pending_approvals, :integer, default: 0)
    field(:pending_questions, :integer, default: 0)
    field(:cost_micros, :integer, default: 0)

    # How far the ledger has got through this session's log. A cursor between the pod's
    # log and `usage_records`, carried back to the pod on every batch so it knows what
    # it still owes; behind is safe and costs a re-fold, ahead is not possible.
    field(:usage_seq, :integer, default: 0)

    # Where this session was forked from, if it was. A projection of the child's first
    # event, kept here so a lineage view does not have to fetch a key and open a segment
    # to draw an arrow. Nullable on the parent's erasure: a child outlives its parent, and
    # the pointer is the only thing that may break.
    belongs_to(:parent_session, __MODULE__, type: :string, foreign_key: :parent_session_id)
    field(:parent_seq, :integer)
    field(:fork_reason, :string)

    # Fixed at creation: what started this session, and what it was allowed.
    field(:origin, :map)
    field(:terms, :map)
    # The trigger and the run that made it, where a run did: written once by the run, never
    # by a create's parameters, and null again once the trigger is deleted.
    field(:trigger_id, :binary_id)
    field(:run_id, :binary_id)
    # Held only while a session waits for a worker, and cleared when it gets one.
    field(:pending_prompt, :string)

    field(:reviewed_by, :string)
    field(:reviewed_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "What a worker may say a session is doing."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "Whose session it is: a team's, or a person's own."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "How long a session may last: `throwaway`, `normal` or `persistent`."
  @spec lifespans() :: [String.t()]
  def lifespans, do: @lifespans

  @doc "The kinds of thing that start a session."
  @spec origins() :: [String.t()]
  def origins, do: @origins

  @fields [
    :id,
    :owner_id,
    :owner_subject,
    :private_to,
    :team_id,
    :profile,
    :kind,
    :visibility,
    :state,
    :epoch,
    :worker_id,
    :device,
    :key_version,
    :rekey_due,
    :title,
    :agent,
    :workspace_source,
    :repository,
    :github,
    :repositories,
    :bundle_version,
    :bundle_channel,
    :bundle_raise_to,
    :bundle_raise_by,
    :lifespan,
    :pinned,
    :pinned_by,
    :pinned_at,
    :archived,
    :archived_by,
    :archived_at,
    :last_active_at,
    :last_seq,
    :head_hash,
    :object_bytes,
    :workspace_bytes,
    :checkpoint_seq,
    :status,
    :done_reason,
    :failed_reason,
    :pending_approvals,
    :pending_questions,
    :cost_micros,
    :usage_seq,
    :parent_session_id,
    :parent_seq,
    :fork_reason,
    :origin,
    :pending_prompt,
    :terms,
    :reviewed_by,
    :reviewed_at
  ]

  @doc """
  The session and archive a rerun's run started on a copy of the files of, as a row says it,
  or nil.
  """
  @spec rerun_of(t()) :: map() | nil
  def rerun_of(%__MODULE__{fork_reason: "rerun", parent_session_id: parent, parent_seq: seq})
      when is_binary(parent),
      do: %{"session_id" => parent, "seq" => seq}

  def rerun_of(%__MODULE__{}), do: nil

  @doc """
  Every repository the session holds, first the one it was created on. A row a plane from
  before the list wrote has its one repository at the workspace's root, with its record.
  """
  @spec repositories(t()) :: [map()]
  def repositories(%__MODULE__{repositories: [_ | _] = repositories}), do: repositories

  def repositories(%__MODULE__{repository: %{} = repository, github: github}),
    do: [Map.merge(repository, %{"path" => ".", "github" => github || %{}})]

  def repositories(%__MODULE__{}), do: []

  @doc """
  The columns that say what a session holds, from its list: `repositories`, and
  `repository` and `github` as its first entry's (or none).
  """
  @spec holding([map()]) :: map()
  def holding([]), do: %{repositories: [], repository: nil, github: nil}

  def holding([first | _] = repositories) do
    %{
      repositories: repositories,
      repository: Map.take(first, ["owner", "name", "ref"]),
      github: blank_record(first["github"])
    }
  end

  defp blank_record(record) when record == %{}, do: nil
  defp blank_record(record), do: record

  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(session, attrs) do
    session
    |> cast(attrs, @fields)
    |> validate_required([:id, :owner_subject])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:state, @states)
    |> validate_inclusion(:visibility, @visibilities)
    |> validate_inclusion(:lifespan, @lifespans)
    |> validate_inclusion(:fork_reason, @fork_reasons)
    |> validate_lineage()
    |> validate_shape()
    |> validate_inclusion(:status, @statuses)
    |> validate_number(:pending_approvals, greater_than_or_equal_to: 0)
    |> validate_number(:pending_questions, greater_than_or_equal_to: 0)
    |> validate_number(:cost_micros, greater_than_or_equal_to: 0)
    |> validate_number(:usage_seq, greater_than_or_equal_to: 0)
    |> check_constraint(:kind, name: :sessions_kind_shape)
    |> check_constraint(:lifespan, name: :sessions_lifespan_word)
  end

  # A fork says all three things or none of them. Half a lineage — a parent with no point,
  # or a point with no parent — is a row that draws an arrow nobody can follow.
  defp validate_lineage(changeset) do
    case get_field(changeset, :parent_session_id) do
      nil -> refute_present(changeset, [:parent_seq, :fork_reason], "no fork, so no")
      _forked -> validate_required(changeset, [:parent_seq, :fork_reason])
    end
  end

  # The database has the same rule as a constraint, because the row is what a placement
  # reads and application code is not the only thing that writes it. This is here so the
  # caller gets a field and a sentence rather than a constraint error.
  defp validate_shape(changeset) do
    case get_field(changeset, :kind) do
      "private" ->
        refute_present(changeset, [:profile, :team_id, :worker_id], "a private session has no")

      _team ->
        validate_required(changeset, [:profile])
    end
  end

  defp refute_present(changeset, fields, why) do
    Enum.reduce(fields, changeset, fn field, acc ->
      case get_field(acc, field) do
        nil -> acc
        _set -> add_error(acc, field, "#{why} #{field}")
      end
    end)
  end
end
