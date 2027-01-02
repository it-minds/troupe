defmodule Troupe.Plane.Sessions do
  @moduledoc """
  The session index, and who may see what.

  Metadata only. The interesting operations are the ones that must not be decided
  twice: placing a session on a pod, and bumping its epoch when it is activated
  somewhere else. Both are conditional writes here rather than read-then-write, so two
  replicas racing produce one winner and one clear refusal.
  """

  import Ecto.Query

  alias Troupe.Plane.Fleet.Worker
  alias Troupe.Plane.Identity.{Team, User}
  alias Troupe.Plane.Repo
  alias Troupe.Plane.Sessions.{ACL, Anchor, Session, Share}
  alias Troupe.Plane.Settings.Ladder
  alias Troupe.Protocol.Digest

  # A session somebody has erased, whether or not its key is gone yet. Nothing writes one
  # back into play: not a placement, not a pod's answer that it started it, not a wait. An
  # erasure that lands while the scaler is placing the session would otherwise be undone
  # when the pod answers, leaving a row counted against the profile's ceiling, and given a
  # worker, with nothing behind it.
  @erasing ["erasure_pending", "erased"]

  # -- creating and placing ---------------------------------------------------

  @doc "Record a session the plane has agreed to create."
  @spec create(map()) :: {:ok, Session.t()} | {:error, Ecto.Changeset.t()}
  def create(attrs) do
    attrs = Map.put_new(attrs, :last_active_at, DateTime.utc_now())

    %Session{}
    |> Session.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Put a session on a pod: the pod's slot is the session's, and the row stays `pending`
  until the pod has answered that it has the session (`admitted/1`).

  Written in the same call that grants the reservation, so a placement that existed
  only in a process cannot be lost with the replica that made it. Not `active`: a reader
  that took the row for running would hand out the pod's endpoint for a session the pod
  has not made yet, and on a cold pod that is a quarter of a minute.
  """
  @spec place(String.t(), Worker.t()) :: {:ok, Session.t()} | {:error, :not_found | :erased}
  def place(session_id, %Worker{} = worker) do
    now = DateTime.utc_now()

    # One statement rather than a read and a write: this is on the path of every
    # create, behind a single actor, and two round trips there is two round trips every
    # session pays for.
    {count, sessions} =
      Repo.update_all(
        from(s in Session, where: s.id == ^session_id and s.state not in @erasing, select: s),
        set: [worker_id: worker.id, state: "pending", last_active_at: now, updated_at: now]
      )

    case {count, sessions} do
      {1, [session]} -> {:ok, session}
      _ -> missing_or_erased(session_id)
    end
  end

  # Why a write fenced on the session not being erased wrote nothing.
  defp missing_or_erased(session_id) do
    if Repo.get(Session, session_id), do: {:error, :erased}, else: {:error, :not_found}
  end

  @doc """
  Take a session off its pod, returning which pod that was.

  Which pod it *was* on has to be read before it is cleared, so this is two statements
  where `place/2` is one. Releasing is not on the path of every create, so that is the
  right way round.
  """
  @spec unplace(String.t()) :: {:ok, Ecto.UUID.t() | nil} | :ok
  def unplace(session_id) do
    case Repo.one(from(s in Session, where: s.id == ^session_id, select: s.worker_id)) do
      nil ->
        :ok

      worker_id ->
        Repo.update_all(
          from(s in Session, where: s.id == ^session_id),
          set: [worker_id: nil, updated_at: DateTime.utc_now()]
        )

        {:ok, worker_id}
    end
  end

  @doc """
  The sessions a pod is holding, by id.

  What a drain waits on: the pod says it is empty and the plane checks its own record
  before agreeing, because a pod reporting success while the index still shows sessions
  on it is exactly the case where believing the pod would lose them.
  """
  @spec on_worker(Ecto.UUID.t()) :: [String.t()]
  def on_worker(worker_id) do
    Repo.all(
      from(s in Session,
        where: s.worker_id == type(^worker_id, :binary_id) and s.state == "active",
        select: s.id,
        order_by: s.id
      )
    )
  end

  @doc """
  The sessions a pod is holding that were placed on it, or woken, before `placed_before`.

  What a pod's answer to `session.index` is held against. A session placed after the
  question was asked, or a moment before it while its activation was still on its way to
  the pod, is not one the answer could have named, so it is not judged by it.
  """
  @spec on_worker(Ecto.UUID.t(), DateTime.t()) :: [String.t()]
  def on_worker(worker_id, placed_before) do
    Repo.all(
      from(s in Session,
        where:
          s.worker_id == type(^worker_id, :binary_id) and s.state == "active" and
            s.last_active_at < ^placed_before,
        select: s.id,
        order_by: s.id
      )
    )
  end

  @doc """
  Sessions counted as running that name no pod, and that nothing has written for
  `quiet_ms`.

  A session is `active` with no pod only for the moment between its row and its placement,
  at a create or a wake. One still so after that was left there by a rescue or a wake that
  stopped half way, or a pod row deleted under it, and nothing reaches it through a pod:
  the scaler counts it and keeps a pod of its profile up for it. A session waiting for room
  (`pending`) has no pod by design and is not one of these.
  """
  @spec adrift(non_neg_integer()) :: [Session.t()]
  def adrift(quiet_ms) do
    cutoff = DateTime.add(DateTime.utc_now(), -quiet_ms, :millisecond)

    Repo.all(
      from(s in Session,
        where: s.state == "active" and is_nil(s.worker_id) and s.updated_at < ^cutoff,
        order_by: s.id
      )
    )
  end

  @doc """
  Sessions a pod was given and that are still not started on it, nothing having written
  them for `quiet_ms`.

  A pod is given thirty seconds to answer the `session.activate` that starts a session,
  and whoever asked writes the row either way: `active` when it answered, back to waiting
  or asleep when it did not. One still so after that was left by a plane replica that went
  away while it waited, and nothing else moves it: `pending_for/2` does not place it again.
  """
  @spec unstarted(non_neg_integer()) :: [Session.t()]
  def unstarted(quiet_ms) do
    cutoff = DateTime.add(DateTime.utc_now(), -quiet_ms, :millisecond)

    Repo.all(
      from(s in Session,
        where: s.state == "pending" and not is_nil(s.worker_id) and s.updated_at < ^cutoff,
        order_by: s.id
      )
    )
  end

  @doc "How many of a profile's sessions `adrift/1` would answer."
  @spec adrift_count(String.t(), non_neg_integer()) :: non_neg_integer()
  def adrift_count(profile, quiet_ms) do
    cutoff = DateTime.add(DateTime.utc_now(), -quiet_ms, :millisecond)

    Repo.one(
      from(s in Session,
        where:
          s.profile == ^profile and s.state == "active" and is_nil(s.worker_id) and
            s.updated_at < ^cutoff,
        select: count(s.id)
      )
    )
  end

  @doc """
  How many slots each pod of a profile has given, from the database: its active sessions
  and the ones it is starting (`pending` with the pod named).
  """
  @spec active_counts_by_worker(String.t()) :: %{Ecto.UUID.t() => non_neg_integer()}
  def active_counts_by_worker(profile) do
    Repo.all(
      from(s in Session,
        where:
          s.profile == ^profile and s.state in ["active", "pending"] and
            not is_nil(s.worker_id),
        group_by: s.worker_id,
        select: {s.worker_id, count(s.id)}
      )
    )
    |> Map.new()
  end

  @doc """
  What a profile is being asked to run: sessions active now, and sessions waiting.

  Both, because the scaler has to bring up room for the ones waiting as well as keep it
  for the ones running — a count of the active alone would settle at exactly the capacity
  that is already full. One a pod is starting is `pending` and counted once, there.
  """
  @spec demand_for(String.t()) :: %{active: non_neg_integer(), pending: non_neg_integer()}
  def demand_for(profile) do
    counts =
      Repo.all(
        from(s in Session,
          where: s.profile == ^profile and s.state in ["active", "pending"],
          group_by: s.state,
          select: {s.state, count(s.id)}
        )
      )
      |> Map.new()

    %{active: Map.get(counts, "active", 0), pending: Map.get(counts, "pending", 0)}
  end

  @doc """
  Sessions waiting for a worker on this profile, oldest first.

  Oldest first is the whole of the fairness here: a session that has been waiting two
  minutes should be placed before one created a moment ago, and a controller that took
  them in any other order would make the wait unbounded for somebody.

  Oldest by when it began to wait, which is `last_active_at`: set when a session is
  created and again when it is woken. By creation alone, a session made last month and
  woken now would be placed before one created a minute ago that has waited since.

  Not one a pod is starting (`pending` with the pod named): it has its place, and placing
  it again would start it on two pods.
  """
  @spec pending_for(String.t(), non_neg_integer()) :: [Session.t()]
  def pending_for(profile, limit \\ 50) do
    now = DateTime.utc_now()

    Repo.all(
      from(s in Session,
        where: s.profile == ^profile and s.state == "pending" and is_nil(s.worker_id),
        # Nor one its pods could not wake, before its next try is due.
        where:
          is_nil(fragment("?->>'next_at'", s.activation_error)) or
            fragment("(?->>'next_at')::timestamptz <= ?", s.activation_error, ^now),
        order_by: [asc_nulls_first: s.last_active_at, asc: s.inserted_at],
        limit: ^limit
      )
    )
  end

  # The wait after a session's first failed wake: the scaler's pass, which is how often a
  # waiting session was tried before there was a wait. Each failure after doubles it, up to
  # ten minutes.
  @first_wake_wait_ms 15_000
  @longest_wake_wait_ms 600_000

  @doc """
  A pod could not wake the session and said why: the row keeps the class and the sentence,
  counts the try, and says when the next may be made (`activation_error`).

  The wait is the scaler's pass after the first failure, and twice the last one after
  each failure since, up to ten minutes; a person's Try again (`retry/1`) starts it over.
  """
  @spec activation_failed(String.t(), String.t(), String.t(), DateTime.t()) ::
          {:ok, Session.t()} | {:error, :not_found | :erased}
  def activation_failed(session_id, class, message, now \\ DateTime.utc_now()) do
    previous = (get(session_id) || %Session{}).activation_error || %{}
    wait = next_wake_wait(previous)

    unless_erased(session_id,
      activation_error: %{
        "class" => class,
        "message" => message,
        "attempts" => (previous["attempts"] || 0) + 1,
        "last_at" => DateTime.to_iso8601(now),
        "next_at" => now |> DateTime.add(wait, :millisecond) |> DateTime.to_iso8601()
      }
    )
  end

  defp next_wake_wait(%{"last_at" => last, "next_at" => next})
       when is_binary(last) and is_binary(next) do
    with {:ok, last, _} <- DateTime.from_iso8601(last),
         {:ok, next, _} <- DateTime.from_iso8601(next) do
      min(max(DateTime.diff(next, last, :millisecond), @first_wake_wait_ms) * 2, @longest_wake_wait_ms)
    else
      _unreadable -> @first_wake_wait_ms
    end
  end

  defp next_wake_wait(_first_or_retried), do: @first_wake_wait_ms

  @doc """
  The session woke: no failure kept on its row any more.
  """
  @spec woke(String.t()) :: :ok
  def woke(session_id) do
    Repo.update_all(
      from(s in Session, where: s.id == ^session_id and not is_nil(s.activation_error)),
      set: [activation_error: nil, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc """
  A person's Try again on a session its pods could not wake: the next try is due now and the
  wait after it starts over at the first, the failure and its count kept until one wakes
  it. `{:error, :parked}` for one parked read-only, which nothing wakes; a session with no
  failure kept is answered as it is.
  """
  @spec retry(String.t()) :: {:ok, Session.t()} | {:error, :parked | :not_found | :erased}
  def retry(session_id) do
    case get(session_id) do
      nil ->
        {:error, :not_found}

      %Session{state: "read_only"} ->
        {:error, :parked}

      %Session{activation_error: %{} = error} ->
        unless_erased(session_id, activation_error: Map.put(error, "next_at", nil))

      %Session{} = session ->
        {:ok, session}
    end
  end

  @doc """
  Mark a session as waiting for a worker, keeping the prompt until there is one.

  The prompt is the only piece of session *content* the plane ever holds, and it holds
  it here for the same reason it carries it in `session.activate`: a session with nobody
  attached has to do its first turn alone, and a wait that dropped the prompt would
  produce a session that started and then sat there. It is cleared the moment the
  session is placed.
  """
  @spec wait(String.t(), String.t() | nil) :: {:ok, Session.t()} | {:error, :not_found | :erased}
  def wait(session_id, prompt),
    do: unless_erased(session_id, state: "pending", pending_prompt: prompt)

  @doc """
  The session's pod has it: `active` from now, no longer waiting, and its prompt sent.

  Written once the pod has answered the `session.activate` that started or restored it,
  never before, so a row that says `active` on a pod is one that pod can serve.
  `:erased` when it was erased while its pod was starting it, which leaves it erased.
  """
  @spec admitted(String.t()) :: {:ok, Session.t()} | {:error, :not_found | :erased}
  def admitted(session_id), do: unless_erased(session_id, state: "active", pending_prompt: nil)

  defp unless_erased(session_id, fields) do
    {count, sessions} =
      Repo.update_all(
        from(s in Session, where: s.id == ^session_id and s.state not in @erasing, select: s),
        set: Keyword.put(fields, :updated_at, DateTime.utc_now())
      )

    case {count, sessions} do
      {1, [session]} -> {:ok, session}
      _ -> missing_or_erased(session_id)
    end
  end

  # -- lifecycle --------------------------------------------------------------

  @doc """
  Bump a session's epoch, but only if it is still dormant.

  The condition is the whole point. Two activations racing both read "dormant"; the
  update is what decides between them, and the loser is told the session is no longer
  dormant rather than being handed a second epoch.
  """
  @spec activate(String.t()) :: {:ok, Session.t()} | {:error, :not_dormant | :not_found}
  def activate(session_id) do
    {count, sessions} =
      Repo.update_all(
        from(s in Session,
          where: s.id == ^session_id and s.state == "dormant",
          select: s
        ),
        inc: [epoch: 1],
        set: [state: "active", last_active_at: DateTime.utc_now(), updated_at: DateTime.utc_now()]
      )

    case {count, sessions} do
      {1, [session]} ->
        {:ok, session}

      {0, _} ->
        if Repo.get(Session, session_id), do: {:error, :not_dormant}, else: {:error, :not_found}
    end
  end

  @doc """
  Record that a session has gone dormant, with the sequence it sealed at.

  The worker is cleared here rather than being left to whoever calls `Placement.release`
  next. `put_fields/2` drops nils on purpose — a pod reporting three of four lifecycle
  fields must not blank the fourth — so `worker_id: nil` through that path was silently
  discarded, and a dormant session went on naming the pod it was no longer on until a
  release happened to land. Every reader of `worker_id` filters on `state == "active"`,
  which is why it took a test asserting the row directly to see it.

  A read-only or erased session, or one whose erasure is pending, is left as it is, and
  `{:error, :parked}` says so. The plane parks and erases without waiting for the pod, so
  the pod's report of a dormancy can arrive afterwards, and `dormant` is a state the next
  activation starts from — and one that takes an erased session off the list a pod
  carries out when it enrols. The state is read under the row's lock, so a park or an
  erasure landing at the same moment is wholly before this or wholly after it (Decisions
  697 and 811).
  """
  @spec dormant(String.t(), map()) :: {:ok, Session.t()} | {:error, :parked | term()}
  def dormant(session_id, attrs \\ %{}) do
    unless_parked(session_id, fn ->
      put_fields(session_id, Map.merge(attrs, asleep()), clear: [:worker_id])
    end)
  end

  # Asleep from now, and active until now: what a throwaway session's window is counted from,
  # since a pod writes the row's `last_active_at` only as it places or wakes the session.
  defp asleep, do: %{state: "dormant", last_active_at: DateTime.utc_now()}

  @doc """
  `dormant/2` for a session the plane puts to sleep itself, only while it is still
  `active` where the plane found it: on the pod `worker_id` names, or on none for `nil`;
  or still being started on the pod `worker_id` names (`pending` with that pod).

  A rescue reads which sessions to mark and then marks them, and a session placed, woken
  or moved in between is no longer the one it read: marking it would put to sleep a
  session a pod has just taken. `{:error, :moved}` says so and changes nothing.
  """
  @spec dormant_on(String.t(), Ecto.UUID.t() | nil) ::
          {:ok, Session.t()} | {:error, :parked | :moved | :not_found | term()}
  def dormant_on(session_id, worker_id) do
    unless_parked(session_id, fn ->
      case Repo.one(from(s in Session, where: s.id == ^session_id, select: {s.state, s.worker_id})) do
        {"active", ^worker_id} -> put_fields(session_id, asleep(), clear: [:worker_id])
        {"pending", ^worker_id} when is_binary(worker_id) ->
          put_fields(session_id, asleep(), clear: [:worker_id])

        _moved -> {:error, :moved}
      end
    end)
  end

  @doc """
  Make a session read-only, because its profile is gone or its team lost the grant.

  A prompt kept for a session that was waiting for room goes with it: it was held only to
  be sent when the session was placed, and a read-only session never is.

  `keep_prompt: true` leaves it: for a session parked for its agent before it ever ran, which
  its owner can move to another agent and which then sends the prompt it waited with.
  """
  @spec read_only(String.t(), keyword()) :: {:ok, Session.t()} | {:error, term()}
  def read_only(session_id, opts \\ []) do
    cleared =
      if Keyword.get(opts, :keep_prompt, false), do: [:worker_id], else: [:worker_id, :pending_prompt]

    put_fields(session_id, %{state: "read_only"}, clear: cleared)
  end

  @doc """
  The prompt a session held for its first start has been sent to a pod: it is held no
  longer, and a later start replays the log, in which it is the first input.
  """
  @spec prompt_sent(String.t()) :: :ok
  def prompt_sent(session_id) do
    Repo.update_all(from(s in Session, where: s.id == ^session_id and not is_nil(s.pending_prompt)),
      set: [pending_prompt: nil, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc """
  Park a session whose tree a pod could not put back (Decision 661): read-only, off its
  worker. History stays readable and nothing activates it again, which is better than
  every client that opens it meeting the same failure.

  Fenced on the epoch like `put_status/2` when the pod names one, so a pod still running
  an older epoch cannot park a session a newer one is serving. Saying it about a session
  already parked, or erased, or unknown, changes nothing and is not an error.
  """
  @spec unrestorable(String.t(), integer() | nil) ::
          {:ok, non_neg_integer()} | {:error, :stale_epoch}
  def unrestorable(session_id, epoch) do
    now = DateTime.utc_now()

    query =
      from(s in Session,
        where: s.id == ^session_id and s.state in ["pending", "active", "dormant"]
      )

    query = if is_integer(epoch), do: from(s in query, where: s.epoch <= ^epoch), else: query

    case Repo.update_all(query, set: [state: "read_only", worker_id: nil, updated_at: now]) do
      {0, _} ->
        case Repo.get(Session, session_id) do
          %Session{state: state} when state in ["pending", "active", "dormant"] ->
            {:error, :stale_epoch}

          _parked_erased_or_unknown ->
            {:ok, 0}
        end

      {count, _} ->
        {:ok, count}
    end
  end

  @doc """
  Overwrite a row from a rebuild.

  Unlike `put_fields/2`, a nil here *is* the answer: a rebuild reconstructs the whole
  row from storage, and a field storage does not have is a field the index should not
  claim to know.
  """
  @spec put_rebuilt(String.t(), map()) :: {:ok, Session.t()} | {:error, term()}
  def put_rebuilt(session_id, attrs) do
    case Repo.get(Session, session_id) do
      nil -> {:error, :not_found}
      session -> session |> Session.changeset(attrs) |> Repo.update()
    end
  end

  @doc """
  The sessions a team has running on a profile, or waiting for room on it.

  What a revoked grant parks one at a time, each giving back its slot and its budget
  slice, before `read_only_for/2` freezes the rest in one statement. A waiting session
  holds a slice from the moment it was created, and nothing else would give it back.
  """
  @spec holding_for(Ecto.UUID.t(), String.t()) :: [Session.t()]
  def holding_for(team_id, profile) do
    Repo.all(
      from(s in Session,
        where:
          s.team_id == ^team_id and s.profile == ^profile and s.state in ["active", "pending"],
        order_by: s.id
      )
    )
  end

  @doc """
  Make every session a team has on a profile read-only, because the grant is gone.

  Reads still work — history is history, and a team losing a grant is not a reason to
  hide what it already did — but nothing activates again. Active sessions are included:
  the grant is what made them allowed, and it is no longer there. `Identity.revoke/2`
  parks those first, and the waiting ones, because this statement clears the `worker_id`
  their slots are found by and gives back no budget.
  """
  @spec read_only_for(Ecto.UUID.t(), String.t()) :: non_neg_integer()
  def read_only_for(team_id, profile) do
    {count, _} =
      Repo.update_all(
        from(s in Session,
          where:
            s.team_id == ^team_id and s.profile == ^profile and s.state in ["active", "dormant"]
        ),
        set: [state: "read_only", worker_id: nil, updated_at: DateTime.utc_now()]
      )

    count
  end

  @doc """
  The team sessions a person owns that are running or waiting for room: what removing the
  person parks one at a time (`Drain.withdraw/1`), each giving back its slot and its
  slice, before `hand_to_removed/2` freezes the rest.
  """
  @spec holding_owned_by(String.t()) :: [Session.t()]
  def holding_owned_by(subject) do
    Repo.all(
      from(s in Session,
        where:
          s.owner_subject == ^subject and s.kind == "team" and s.state in ["active", "pending"],
        order_by: s.id
      )
    )
  end

  @doc """
  Every session a removed person owns, read-only and owned by their tombstone's marker
  from now on. The count of them.

  Read-only as a revoked grant leaves a team's: history is history, and nothing activates
  them again. Owned by the marker rather than by their subject, so that somebody the
  provider later sends under the same subject is somebody new, who does not see them. The
  sessions' other names, who pinned or reviewed one, are history and stay.
  """
  @spec hand_to_removed(String.t(), String.t()) :: non_neg_integer()
  def hand_to_removed(subject, marker) do
    now = DateTime.utc_now()

    Repo.update_all(
      from(s in Session,
        where: s.owner_subject == ^subject and s.state in ["active", "dormant", "pending"]
      ),
      set: [state: "read_only", worker_id: nil, pending_prompt: nil, updated_at: now]
    )

    {count, _} =
      Repo.update_all(from(s in Session, where: s.owner_subject == ^subject),
        set: [owner_subject: marker, updated_at: now]
      )

    count
  end

  @doc """
  End every way a removed person had into somebody else's session: their ACL entries go,
  and the shares made out to them are revoked, by `by`. Who granted or made those is
  history, and the rows that say so stay where they are kept.
  """
  @spec drop_access(String.t(), String.t()) :: :ok
  def drop_access(subject, by) do
    Repo.delete_all(from(a in ACL, where: a.subject == ^subject))

    now = DateTime.utc_now()

    Repo.update_all(
      from(s in Share, where: s.audience == ^subject and is_nil(s.revoked_at)),
      set: [revoked_at: now, revoked_by: by, revoked_reason: "person removed", updated_at: now]
    )

    :ok
  end

  @doc """
  Record which bundle version, of which channel, a session is pinned to: once a pod has
  started it there. A raise it owed up to that version is taken.
  """
  @spec pin_bundle(String.t(), integer(), String.t() | nil) :: {:ok, Session.t()} | {:error, term()}
  def pin_bundle(session_id, version, channel \\ nil) do
    case Repo.get(Session, session_id) do
      nil ->
        {:error, :not_found}

      session ->
        attrs =
          %{bundle_version: version}
          |> then(&if(channel, do: Map.put(&1, :bundle_channel, channel), else: &1))
          |> Map.merge(raise_taken(session, version))

        session |> Session.changeset(attrs) |> Repo.update()
    end
  end

  # A raise owed up to the version a pod now runs is no longer owed.
  defp raise_taken(%Session{bundle_raise_to: to}, version)
       when is_integer(to) and is_integer(version) and to <= version,
       do: %{bundle_raise_to: nil, bundle_raise_by: nil}

  defp raise_taken(_session, _version), do: %{}

  @doc """
  Owe a session a raise to `version` of its channel, asked by `by`: kept until a pod starts
  it on that version, at once, at its root's next rest, or at its next wake.
  """
  @spec owe_raise(String.t(), integer(), String.t()) :: {:ok, Session.t()} | {:error, term()}
  def owe_raise(session_id, version, by),
    do: put_fields(session_id, %{bundle_raise_to: version, bundle_raise_by: by})

  @doc """
  A session parked because its pod would not run it as its agent, given another and put
  back to sleep: `dormant`, with no `failed_reason`, so the next open wakes it as `agent`.
  One conditional write, so a session that is no longer parked so, by a second move or an
  erasure, is `{:error, :not_parked}` and stays as it is.
  """
  @spec unpark_as(String.t(), String.t()) :: {:ok, Session.t()} | {:error, :not_parked}
  def unpark_as(session_id, agent) do
    query =
      from(s in Session,
        where: s.id == ^session_id and s.state == "read_only" and s.failed_reason == "agent_not_here",
        select: s
      )

    case Repo.update_all(query,
           set: [agent: agent, state: "dormant", failed_reason: nil, updated_at: DateTime.utc_now()]
         ) do
      {1, [session]} -> {:ok, session}
      {0, _} -> {:error, :not_parked}
    end
  end

  @doc """
  The agent a session no pod runs is recorded as, changed from `from` to `to`: one asleep or
  waiting for a place, which its next start sends `to`. A session that started, moved or was
  erased since it was read is `{:error, :moved}` and stays as it is.
  """
  @spec rename_agent(String.t(), String.t(), String.t()) :: {:ok, Session.t()} | {:error, :moved}
  def rename_agent(session_id, from, to) do
    query =
      from(s in Session,
        where: s.id == ^session_id and s.agent == ^from and s.state in ["dormant", "pending"],
        select: s
      )

    case Repo.update_all(query, set: [agent: to, updated_at: DateTime.utc_now()]) do
      {1, [session]} -> {:ok, session}
      {0, _} -> {:error, :moved}
    end
  end

  @doc """
  The pod sessions on `profile` recorded as running as `agent` that a move of every one of
  them reaches: asleep, waiting, running, and parked because their pod would not run them
  as it. Parked for another reason, erased or on a computer, a session is not one. `:all`
  for every team, or the ids of the teams an administrator sees.
  """
  @spec naming_agent(String.t(), String.t(), :all | [Ecto.UUID.t()]) :: [Session.t()]
  def naming_agent(profile, agent, teams) do
    query =
      from(s in Session,
        where:
          s.profile == ^profile and s.agent == ^agent and s.kind == "team" and
            (s.state in ["dormant", "pending", "active"] or
               (s.state == "read_only" and s.failed_reason == "agent_not_here")),
        order_by: s.id
      )

    case teams do
      :all -> Repo.all(query)
      ids -> Repo.all(from(s in query, where: s.team_id in ^ids))
    end
  end

  @doc """
  How many pod sessions on `profile` that are not erased are recorded as running as an
  agent outside `agents`: what a bundle that offers only `agents` there leaves without the
  agent they run as. A row with no agent runs the profile's default and is not counted.
  """
  @spec count_off_agents(String.t(), [String.t()]) :: non_neg_integer()
  def count_off_agents(profile, agents) do
    Repo.one(
      from(s in Session,
        where:
          s.profile == ^profile and s.kind == "team" and not is_nil(s.agent) and
            s.agent not in ^agents and s.state not in ^@erasing,
        select: count(s.id)
      )
    )
  end

  @doc "Set a session's lifecycle state directly. Erasure is the only caller."
  @spec put_state(String.t(), String.t()) :: {:ok, Session.t()} | {:error, term()}
  def put_state(session_id, state), do: put_fields(session_id, %{state: state})

  @doc "Name a session, or take its name off with `nil`."
  @spec retitle(String.t(), String.t() | nil) :: {:ok, Session.t()} | {:error, term()}
  def retitle(session_id, title) do
    case Repo.get(Session, session_id) do
      nil -> {:error, :not_found}
      session -> session |> Session.changeset(%{title: title}) |> Repo.update()
    end
  end

  @doc """
  Who may open a session besides its owner and the people invited: `team` for every member
  of its team, `private` for nobody else. Its invitations are rows of their own and stay.
  """
  @spec set_visibility(String.t(), String.t()) :: {:ok, Session.t()} | {:error, term()}
  def set_visibility(session_id, visibility) do
    case Repo.get(Session, session_id) do
      nil -> {:error, :not_found}
      session -> session |> Session.changeset(%{visibility: visibility}) |> Repo.update()
    end
  end

  @doc """
  How long a session lasts: `throwaway`, `normal` or `persistent` (`Session.lifespans/0`).
  Its owner's to change; the harness checks that, and audits it.
  """
  @spec set_lifespan(String.t(), String.t()) :: {:ok, Session.t()} | {:error, term()}
  def set_lifespan(session_id, lifespan) do
    case Repo.get(Session, session_id) do
      nil -> {:error, :not_found}
      session -> session |> Session.changeset(%{lifespan: lifespan}) |> Repo.update()
    end
  end

  @doc """
  Change the repositories a session holds: `change` is given the list as it is under the
  row's lock and answers the new one, or `{:error, reason}` to leave it. `repository` and
  `github` are written as its first entry's (`Session.holding/1`).
  """
  @spec put_repositories(String.t(), ([map()] -> {:ok, [map()]} | {:error, term()})) ::
          {:ok, Session.t()} | {:error, term()}
  def put_repositories(session_id, change) do
    Repo.transaction(fn ->
      locked = Repo.one(from(s in Session, where: s.id == ^session_id, lock: "FOR UPDATE"))

      case changed_repositories(locked, change) do
        {:ok, updated} -> updated
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp changed_repositories(nil, _change), do: {:error, :not_found}

  defp changed_repositories(session, change) do
    with {:ok, entries} <- change.(Session.repositories(session)) do
      session |> Session.changeset(Session.holding(entries)) |> Repo.update()
    end
  end

  @doc """
  Keep a session at the top of the list, or let it go from there: the list's order and
  nothing more. What keeps a session from being cleared away is its lifespan.

  Recorded with who did it and when, because a pin is a decision somebody made about how
  everybody's list reads and a team admin is entitled to see whose.
  """
  @spec pin(String.t(), boolean(), String.t()) :: {:ok, Session.t()} | {:error, term()}
  def pin(session_id, pinned?, actor) do
    case Repo.get(Session, session_id) do
      nil ->
        {:error, :not_found}

      session ->
        attrs =
          if pinned? do
            %{pinned: true, pinned_by: actor, pinned_at: DateTime.utc_now()}
          else
            %{pinned: false}
          end

        session |> Session.changeset(attrs) |> Repo.update()
    end
  end

  @doc """
  Archive a session, taking it out of the session list for everyone who sees it, or bring
  it back. Recorded with who did it and when, as a pin is; unarchiving keeps them as the
  last time it was archived.
  """
  @spec archive(String.t(), boolean(), String.t()) :: {:ok, Session.t()} | {:error, term()}
  def archive(session_id, archived?, actor) do
    case Repo.get(Session, session_id) do
      nil ->
        {:error, :not_found}

      session ->
        attrs =
          if archived? do
            %{archived: true, archived_by: actor, archived_at: DateTime.utc_now()}
          else
            %{archived: false}
          end

        session |> Session.changeset(attrs) |> Repo.update()
    end
  end

  @doc """
  Remove a session row outright.

  Only for unwinding a `session.create` that did not complete: a row whose placement or
  budget was refused was never a session, and leaving it behind would put a phantom in
  everybody's listing. A session that ever ran is erased, not deleted, because a
  tombstone is the record that it existed.
  """
  @spec delete(String.t()) :: :ok
  def delete(session_id) do
    Repo.delete_all(from(s in Session, where: s.id == ^session_id))
    :ok
  end

  @doc "Record a sealed segment: the index's view of how far a session has got."
  @spec seal(String.t(), map()) :: {:ok, Session.t()} | {:error, term()}
  def seal(session_id, attrs) do
    put_fields(
      session_id,
      Map.take(attrs, [:last_seq, :head_hash, :object_bytes, :workspace_bytes, :checkpoint_seq])
    )
  end

  # -- private sessions -------------------------------------------------------

  @doc """
  Register a session that runs on somebody's own machine.

  The plane learns that it exists and how far it has got. It learns nothing else: the
  bytes are sealed with a key under `troupe/people/<name>/sessions/<id>` that no pod
  and no operator role can read, and the row carries sizes, sequence numbers and hashes.

  Idempotent on the id, because a daemon that seals, loses its connection and retries
  must not end up with two sessions or a rejected one. A first registration mints epoch
  1; a later one is a progress report, fenced. A report on a session that has been erased,
  or whose erasure is pending, is refused with `:erased`: there is nothing left to seal
  into (Decision 756).
  """
  @spec register(String.t(), map()) ::
          {:ok, Session.t()} | {:error, :stale_epoch | :not_yours | :erased | Ecto.Changeset.t()}
  def register(subject, %{"session_id" => session_id} = params) when is_binary(subject) do
    case Repo.get(Session, session_id) do
      nil -> insert_private(subject, session_id, params)
      %Session{} = session -> reseal_private(subject, session, params)
    end
  end

  defp insert_private(subject, session_id, params) do
    %{
      id: session_id,
      owner_subject: subject,
      kind: "private",
      visibility: "private",
      state: "active",
      device: params["device"],
      title: params["title"],
      origin: %{"kind" => "user", "device" => params["device"]},
      last_seq: params["last_seq"] || 0,
      head_hash: params["head_hash"],
      object_bytes: params["object_bytes"] || 0,
      workspace_bytes: params["workspace_bytes"] || 0
    }
    |> Map.merge(registered_lifespan(params["lifespan"]))
    |> create()
  end

  # How long its owner's machine says it lasts, where the word is one: a throwaway private
  # session is erased by this plane's sweep, which destroys its key. Any other word, or
  # none, makes a normal one, as a daemon from before lifespans registers.
  defp registered_lifespan(lifespan) do
    if lifespan in Session.lifespans(), do: %{lifespan: lifespan}, else: %{}
  end

  # A seal carries the epoch the device believes it holds. The device that lost a claim
  # still has a log and still wants to write it; this is where it is told not to, and it
  # is told on the *next seal* rather than at the moment it lost, because nothing reaches
  # a laptop that is not asking.
  defp reseal_private(
         subject,
         %Session{kind: "private", owner_subject: subject, state: state},
         _p
       )
       when state in @erasing,
       do: {:error, :erased}

  defp reseal_private(subject, %Session{kind: "private", owner_subject: subject} = session, p) do
    {count, rows} =
      Repo.update_all(
        from(s in Session,
          where: s.id == ^session.id and s.epoch == ^(p["epoch"] || session.epoch),
          select: s
        ),
        set: seal_fields(session, p)
      )

    case {count, rows} do
      {1, [updated]} -> {:ok, updated}
      {0, _none} -> {:error, :stale_epoch}
    end
  end

  defp reseal_private(_subject, %Session{}, _params), do: {:error, :not_yours}

  # `last_seq` never goes backwards. A retry of an older seal is not a rewind, and a
  # daemon replaying its queue after a restart sends them in whatever order it kept them.
  defp seal_fields(session, params) do
    [
      last_seq: max(params["last_seq"] || 0, session.last_seq),
      last_active_at: DateTime.utc_now(),
      updated_at: DateTime.utc_now()
    ]
    |> put_present(:head_hash, params["head_hash"])
    |> put_present(:device, params["device"])
    |> put_present(:title, params["title"])
    |> put_present(:object_bytes, params["object_bytes"])
    |> put_present(:workspace_bytes, params["workspace_bytes"])
  end

  defp put_present(fields, _key, nil), do: fields
  defp put_present(fields, key, value), do: Keyword.put(fields, key, value)

  @doc """
  Take a private session over on this device.

  The fence between two machines. Both read epoch 3 and both try to move past it; the
  conditional update decides, and the loser learns it lost on its next seal rather than
  by being told — a laptop that is asleep is not listening, and one that is awake is
  about to ask anyway.

  Unlike `activate/1` there is no dormancy condition: a private session has no pod whose
  absence would make it dormant, so "still on the other device" is exactly the case this
  has to resolve rather than refuse.
  """
  @spec claim(String.t(), String.t(), integer(), String.t() | nil) ::
          {:ok, Session.t()} | {:error, :stale_epoch | :not_found | :not_yours | :erased}
  def claim(session_id, subject, from_epoch, device \\ nil) do
    {count, rows} =
      Repo.update_all(
        from(s in Session,
          where:
            s.id == ^session_id and s.epoch == ^from_epoch and s.kind == "private" and
              s.owner_subject == ^subject and s.state not in @erasing,
          select: s
        ),
        inc: [epoch: 1],
        set:
          [state: "active", last_active_at: DateTime.utc_now(), updated_at: DateTime.utc_now()]
          |> put_present(:device, device)
      )

    case {count, rows} do
      {1, [session]} -> {:ok, session}
      {0, _none} -> claim_refusal(session_id, subject)
    end
  end

  defp claim_refusal(session_id, subject) do
    case Repo.get(Session, session_id) do
      nil ->
        {:error, :not_found}

      %Session{kind: "private", owner_subject: ^subject, state: s} when s in @erasing ->
        {:error, :erased}

      %Session{kind: "private", owner_subject: ^subject} ->
        {:error, :stale_epoch}

      %Session{} ->
        {:error, :not_yours}
    end
  end

  @doc """
  Record what the worker says a session is doing.

  One conditional statement, fenced on the epoch: a report from a pod that was presumed
  lost and is still running an older epoch is dropped, because the session has moved on
  and its status is whatever the new pod says. `done_reason` and `failed_reason` are the
  fields where a reported nil is the answer — a session that starts a new turn has no
  done reason any more, and its last turn's failure is not its news — so they are set
  whenever the report carries the key, unlike the counters. A pod from before
  `failed_reason` never sends it, and the column keeps what it had.
  """
  @spec put_status(String.t(), map()) :: {:ok, non_neg_integer()} | {:error, :stale_epoch}
  def put_status(session_id, report) do
    now = DateTime.utc_now()

    fields =
      [updated_at: now]
      |> put_status_field(:status, report["status"])
      |> put_status_field(:pending_approvals, report["pending_approvals"])
      |> put_status_field(:pending_questions, report["pending_questions"])
      |> put_status_field(:cost_micros, report["cost_micros"])
      |> put_status_field(:agent, report["agent"])
      |> put_status_field(:bundle_version, report["bundle_version"])
      |> put_reason(:done_reason, report)
      |> put_reason(:failed_reason, report)

    query = from(s in Session, where: s.id == ^session_id)

    query =
      case report["epoch"] do
        epoch when is_integer(epoch) -> from(s in query, where: s.epoch <= ^epoch)
        _ -> query
      end

    # Before the write: it asks what the row was pinned to until now.
    raise_reached(query, report["bundle_version"])

    case Repo.update_all(query, set: fields) do
      {0, _} ->
        if Repo.get(Session, session_id), do: {:error, :stale_epoch}, else: {:ok, 0}

      {count, _} ->
        {:ok, count}
    end
  end

  # A raise owed up to the version the pod's tree now runs on is taken.
  defp raise_reached(reported, version) when is_integer(version) do
    Repo.update_all(
      # A report of the version the row is still pinned to is the old tree: the raise it is
      # owed may be to a lower number of another channel.
      from(s in reported,
        where: s.bundle_raise_to <= ^version and (is_nil(s.bundle_version) or s.bundle_version != ^version)
      ),
      set: [bundle_raise_to: nil, bundle_raise_by: nil]
    )
  end

  defp raise_reached(_reported, _version), do: :ok

  defp put_status_field(set, :status, status) when is_binary(status) do
    if status in Session.statuses(), do: Keyword.put(set, :status, status), else: set
  end

  defp put_status_field(set, key, value)
       when key in [:pending_approvals, :pending_questions, :cost_micros] do
    if is_integer(value) and value >= 0, do: Keyword.put(set, key, value), else: set
  end

  # The agent the root was switched to, once it has been; a pod reports none before, and
  # the row keeps the one the session was created as.
  defp put_status_field(set, :agent, agent) when is_binary(agent) and agent != "",
    do: Keyword.put(set, :agent, agent)

  # The bundle version the pod's tree runs on: the pin follows it, so a raise the pod kept
  # for its root's rest and then applied lands on the row. A pod pinned to nothing, or from
  # before it said, reports none.
  defp put_status_field(set, :bundle_version, version) when is_integer(version) and version > 0,
    do: Keyword.put(set, :bundle_version, version)

  defp put_status_field(set, _key, _value), do: set

  # Whenever the report carries the key, nil included.
  defp put_reason(set, key, report) do
    case Map.fetch(report, Atom.to_string(key)) do
      {:ok, reason} when is_binary(reason) or is_nil(reason) -> Keyword.put(set, key, reason)
      _absent_or_odd -> set
    end
  end

  @doc """
  Move the ledger's cursor through a session's log, and say where it now is.

  Monotonic by construction: the column takes the greater of what it holds and what is
  offered, so a batch that arrives out of order — a retry of an older one, most often —
  cannot walk the cursor backwards and make a pod resend what is already charged. The
  answer is what the column holds afterwards, which is what the pod deletes up to, so a
  loser of that race is told the truth rather than its own number.

  Not fenced on the epoch, unlike `put_status/2`. A charge is a charge: a pod that has
  since been fenced still made the model calls it is reporting, and refusing them would
  lose money rather than protect anything.
  """
  @spec advance_usage_seq(String.t(), non_neg_integer()) :: non_neg_integer()
  def advance_usage_seq(session_id, seq) when is_integer(seq) and seq >= 0 do
    query =
      from(s in Session,
        where: s.id == ^session_id,
        update: [set: [usage_seq: fragment("greatest(?, ?)", s.usage_seq, ^seq)]],
        select: s.usage_seq
      )

    case Repo.update_all(query, []) do
      {1, [current]} -> current
      _none -> seq
    end
  end

  @doc """
  Mark a session reviewed: a person has read what an unattended run produced.

  Recorded with who and when, because it is the answer to "did anybody look at this",
  and the run it came from is marked by the same call in `Triggers`.
  """
  @spec review(String.t(), String.t()) :: {:ok, Session.t()} | {:error, term()}
  def review(session_id, actor) do
    put_fields(session_id, %{reviewed_by: actor, reviewed_at: DateTime.utc_now()})
  end

  # A field the worker did not report is a field that has not changed. Casting a nil
  # would set the column to NULL instead, which for the counters means a constraint
  # violation and for the rest means losing what was there.
  # Nils are dropped because a pod reporting three of four lifecycle fields must not
  # blank the fourth. `clear:` is how a caller says it means the nil: the fields named
  # there are set to nil after the rejection, which is the difference between "I have
  # nothing to say about the worker" and "there is no worker".
  defp put_fields(session_id, attrs, opts \\ []) do
    cleared = Map.new(Keyword.get(opts, :clear, []), &{&1, nil})

    attrs =
      attrs
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.merge(cleared)

    case Repo.get(Session, session_id) do
      nil -> {:error, :not_found}
      session -> session |> Session.changeset(attrs) |> Repo.update()
    end
  end

  # A write that applies only while the session is neither read-only nor erased, nor on its
  # way to erased, the states nothing brings a session back from. The row is locked while
  # the state is read, so the write cannot land on top of a park or an erasure that
  # committed in between.
  defp unless_parked(session_id, write) do
    Repo.transaction(fn ->
      case Repo.one(from(s in Session, where: s.id == ^session_id, lock: "FOR UPDATE")) do
        nil ->
          Repo.rollback(:not_found)

        %Session{state: state} when state in ["read_only", "erasure_pending", "erased"] ->
          Repo.rollback(:parked)

        %Session{} ->
          written(write.())
      end
    end)
  end

  defp written({:ok, session}), do: session
  defp written({:error, reason}), do: Repo.rollback(reason)

  @doc """
  Record a sealed segment, refusing one from an epoch the session has moved past.

  This is the fence. Epochs are minted by the plane alone and every segment's object key
  carries the epoch it was written under, so a pod that was presumed lost and comes back
  cannot append to a session that has been activated elsewhere — its report is refused
  and the index never sees its events.
  """
  @spec record_anchor(map(), Troupe.Plane.Fleet.Worker.t() | nil) ::
          {:ok, Anchor.t()} | {:error, :stale_epoch | term()}
  def record_anchor(params, _worker \\ nil) do
    session_id = params["session_id"]
    epoch = params["epoch"]

    case Repo.get(Session, session_id) do
      nil ->
        {:error, :not_found}

      %Session{epoch: current} when is_integer(epoch) and epoch < current ->
        {:error, :stale_epoch}

      session ->
        insert_anchor(session, params)
    end
  end

  defp insert_anchor(session, params) do
    attrs = %{
      session_id: session.id,
      epoch: params["epoch"] || session.epoch,
      first_seq: params["first_seq"],
      last_seq: params["last_seq"],
      head_hash: params["head_hash"],
      object_key: params["object_key"],
      bytes: params["bytes"] || 0,
      sealed_at: DateTime.utc_now()
    }

    with {:ok, anchor} <-
           %Anchor{}
           |> Anchor.changeset(attrs)
           |> Repo.insert(
             on_conflict: :nothing,
             conflict_target: [:session_id, :epoch, :last_seq]
           ) do
      seal(session.id, %{
        last_seq: max(params["last_seq"] || 0, session.last_seq),
        head_hash: params["head_hash"] || session.head_hash,
        object_bytes: params["object_bytes"] || session.object_bytes,
        checkpoint_seq: latest_checkpoint(params["checkpoint_seq"], session.checkpoint_seq)
      })

      {:ok, anchor}
    end
  end

  # The latest checkpoint sealed: a report that names one moves it on, and one that names
  # none, or an older one (a sealer started partway knows only what it sealed), keeps it.
  defp latest_checkpoint(reported, kept) when is_integer(reported) and reported > 0,
    do: max(reported, kept || 0)

  defp latest_checkpoint(_reported, kept), do: kept

  @doc "Every sealed segment head the plane holds for a session, oldest first."
  @spec anchors(String.t()) :: [Anchor.t()]
  def anchors(session_id) do
    Repo.all(
      from(a in Anchor, where: a.session_id == ^session_id, order_by: [a.epoch, a.last_seq])
    )
  end

  @doc "The names of these sessions' teams, as `%{team_id => name}`; a session with none is absent."
  @spec team_names([Session.t()]) :: %{Ecto.UUID.t() => String.t()}
  def team_names(sessions) do
    case sessions |> Enum.map(& &1.team_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> %{}
      ids -> Map.new(Repo.all(from(t in Team, where: t.id in ^ids, select: {t.id, t.name})))
    end
  end

  @doc "One session, or `nil`."
  @spec get(String.t()) :: Session.t() | nil
  def get(session_id), do: Repo.get(Session, session_id)

  # -- visibility -------------------------------------------------------------

  @doc """
  The sessions a user can see: the ones they own, the ones they are on the ACL of, and
  the ones their teams share.

  One query, because it is asked on every listing and a three-pass version would drift
  the first time one of them grew a condition the others did not. Most recently active
  first, as it leaves the database, so a `limit` keeps the newest rows: the ACL is asked
  with `exists` rather than joined, because a join needs a `distinct` on the id, and
  Postgres sorts a `DISTINCT ON` by its expression before anything else.
  """
  @spec visible_to(User.t(), keyword()) :: [Session.t()]
  def visible_to(%User{} = user, opts \\ []) do
    team_ids = member_team_ids(user)

    invited =
      from(a in ACL,
        where: a.session_id == parent_as(:session).id and a.subject == ^user.subject,
        select: 1
      )

    query =
      from(s in Session,
        as: :session,
        where:
          s.state != "erased" and
            (is_nil(s.private_to) or s.private_to == ^user.subject or
               s.owner_subject == ^user.subject) and
            (s.owner_subject == ^user.subject or exists(invited) or
               (s.visibility == "team" and s.team_id in ^team_ids)),
        # A session nothing has happened on yet sorts last, and two at the same instant
        # newest made first, so a page boundary falls in the same place twice.
        order_by: [desc_nulls_last: s.last_active_at, desc: s.inserted_at, asc: s.id]
      )

    query
    |> filter(opts)
    |> Repo.all()
  end

  @doc """
  The subjects who may read `session`, the people `visible_to/2` would list it for: its
  owner, everybody on its ACL, and, where it is given to its team, the team's members
  (through the team's links, once each). A service principal is never among them: it has no
  membership and the ACL names people.
  """
  @spec readers(Session.t()) :: [String.t()]
  def readers(%Session{} = session) do
    invited =
      Repo.all(from(a in ACL, where: a.session_id == ^session.id, select: a.subject))

    members =
      if session.visibility == "team" and is_binary(session.team_id) do
        Repo.all(
          from(u in "users",
            join: m in "memberships",
            on: m.user_id == u.id,
            join: l in "team_group_links",
            on: l.group_id == m.group_id,
            where: l.team_id == type(^session.team_id, :binary_id),
            distinct: true,
            select: u.subject
          )
        )
      else
        []
      end

    [session.owner_subject | invited ++ members]
    |> Enum.reject(&(is_nil(&1) or String.starts_with?(&1, "svc:")))
    |> Enum.uniq()
  end

  # The teams whose shared sessions a user may see. A person's come from the identity
  # provider's groups; a service principal's is the one team that owns it, and it has no
  # `users` row to join through.
  defp member_team_ids(%User{kind: "service", principal: %{team_id: team_id}}), do: [team_id]

  # Through the team's links, because a team is a union of groups rather than one. The
  # raw table names are deliberate — `Sessions` may not reach into `Identity`'s schemas
  # any more than the console may reach into `Admin`'s — and `distinct` is load-bearing: a
  # person in two of a team's groups would otherwise put the team in this list twice, and
  # every listing would show their sessions twice.
  defp member_team_ids(%User{id: id}) when is_binary(id) do
    Repo.all(
      from(t in Team,
        join: l in "team_group_links",
        on: l.team_id == type(t.id, :binary_id),
        join: m in "memberships",
        on: m.group_id == type(l.group_id, :binary_id),
        where: m.user_id == type(^id, :binary_id),
        distinct: t.id,
        select: t.id
      )
    )
  end

  defp member_team_ids(_user), do: []

  defp filter(query, opts) do
    Enum.reduce(opts, query, fn
      {:profile, profile}, acc ->
        from(s in acc, where: s.profile == ^profile)

      {:team_id, team_id}, acc ->
        from(s in acc, where: s.team_id == ^team_id)

      {:agent, agent}, acc when is_binary(agent) ->
        from(s in acc, where: s.agent == ^agent)

      {:kind, kind}, acc ->
        from(s in acc, where: s.kind == ^kind)

      {:lifespan, lifespans}, acc ->
        from(s in acc, where: s.lifespan in ^List.wrap(lifespans))

      {:state, states}, acc ->
        from(s in acc, where: s.state in ^List.wrap(states))

      {:status, statuses}, acc ->
        from(s in acc, where: s.status in ^List.wrap(statuses))

      # A row written before origins existed has none, and was a person's. Asked of the
      # kind itself, not of a default put in its place, so the index on it serves both.
      {:origin, "user"}, acc ->
        from(s in acc,
          where:
            fragment("?->>'kind'", s.origin) == "user" or
              is_nil(fragment("?->>'kind'", s.origin))
        )

      {:origin, kind}, acc ->
        from(s in acc, where: fragment("?->>'kind'", s.origin) == ^kind)

      {:trigger, name}, acc ->
        from(s in acc, where: fragment("?->>'trigger'", s.origin) == ^name)

      # One filter for all seven ways a session is started by something other than a
      # person: `source: "any"` is every one of them, and a named source is one. This is
      # what makes "show me everything automated" a single question rather than a union
      # of origin kinds a reader has to know to enumerate.
      {:source, "any"}, acc ->
        from(s in acc, where: not is_nil(fragment("?->>'source'", s.origin)))

      {:source, source}, acc when is_binary(source) ->
        from(s in acc, where: fragment("?->>'source'", s.origin) == ^source)

      # Archived or not: the session list asks for the ones not archived unless told,
      # an administrator's listing asks for neither and sees both.
      {:archived, archived?}, acc when is_boolean(archived?) ->
        from(s in acc, where: s.archived == ^archived?)

      {:needs_review, true}, acc ->
        needs_review(acc)

      {:needs_review, "true"}, acc ->
        needs_review(acc)

      {:limit, limit}, acc when is_integer(limit) ->
        from(s in acc, limit: ^limit)

      _other, acc ->
        acc
    end)
  end

  # What a person has not closed the loop on: a session nobody started by hand, that
  # nobody has marked reviewed. A user's own sessions are never in the queue, because
  # the person who asked for it is the review. A trigger whose review is `none` has said
  # nobody is expected to; its runs say so in their origin, and one with no `review` there
  # (from before it was carried) is reviewed as it always was.
  defp needs_review(query) do
    from(s in query,
      where:
        fragment("?->>'kind'", s.origin) in ["trigger", "a2a"] and
          coalesce(fragment("?->>'review'", s.origin), "required") != "none" and
          is_nil(s.reviewed_at)
    )
  end

  @doc """
  Sessions an administrator may see: metadata, never content.

  A platform admin sees every session; a team admin sees their teams'. Ordered by last
  activity, because the question an admin asks a session list is almost always "what is
  happening now" rather than "what exists".
  """
  @spec for_admin(map(), [Ecto.UUID.t()], keyword()) :: [Session.t()]
  def for_admin(actor, team_ids, opts \\ []) do
    Session
    |> admin_scope(actor, team_ids)
    |> filter(opts)
    |> order_by([s], desc: s.last_active_at)
    |> limit(^Keyword.get(opts, :limit, 200))
    |> Repo.all()
  end

  @doc """
  The sessions forked from this one, which an erasure does *not* take with it.

  A fork is a separate session with its own key, sealed under it from the moment it was
  opened — so erasing a parent destroys the parent's key and leaves every child readable.
  That is the consequence people get wrong, and the count is what the dialog quotes.

  An erased child is left out: it is already gone, and listing it as a survivor would be
  the count saying something is still readable when it is not.
  """
  @spec children_of(String.t()) :: [Session.t()]
  def children_of(session_id) do
    Session
    |> where([s], s.parent_session_id == ^session_id and s.state != "erased")
    |> order_by([s], asc: s.inserted_at)
    |> Repo.all()
  end

  @doc "How many sessions in a state an administrator can see."
  @spec count_for_admin([Ecto.UUID.t()], boolean(), String.t()) :: non_neg_integer()
  def count_for_admin(team_ids, platform_admin?, state) do
    Session
    |> admin_scope(%{role: if(platform_admin?, do: :platform_admin, else: :team_admin)}, team_ids)
    |> where([s], s.state == ^state)
    |> select([s], count(s.id))
    |> Repo.one()
  end

  defp admin_scope(query, %{role: :platform_admin}, _team_ids) do
    from(s in query, where: s.state != "erased")
  end

  defp admin_scope(query, _actor, team_ids) do
    from(s in query, where: s.state != "erased" and s.team_id in ^team_ids)
  end

  @doc """
  How many sessions these people can currently open.

  What an unlink dialog quotes. Counted rather than listed, because the question is *how
  much am I about to take away* and a list of twenty-three session ids is not an answer to
  it. Sessions they own, sessions they are on the ACL of, and their teams' shared ones —
  the same three roads `visible_to/2` takes, because a number that did not match what they
  can actually open would be worse than no number.
  """
  @spec count_visible_to([String.t()]) :: non_neg_integer()
  def count_visible_to([]), do: 0

  def count_visible_to(subjects) do
    Repo.one(
      from(s in Session,
        left_join: a in ACL,
        on: a.session_id == s.id and a.subject in ^subjects,
        left_join: t in Team,
        on: t.id == s.team_id,
        left_join: l in "team_group_links",
        on: l.team_id == type(t.id, :binary_id),
        left_join: m in "memberships",
        on: m.group_id == type(l.group_id, :binary_id),
        left_join: u in User,
        on: u.id == type(m.user_id, :binary_id) and u.subject in ^subjects,
        where:
          s.state != "erased" and
            (s.owner_subject in ^subjects or not is_nil(a.id) or
               (s.visibility == "team" and not is_nil(u.id))),
        distinct: s.id,
        select: s.id
      )
      |> subquery()
      |> select([s], count(s.id))
    )
  end

  @doc """
  How many sessions a team has that are not erased.

  What `Admin.team_disable_preview/2` reports as *kept*: a session's team is recorded at
  create and the column is nulled when the team goes, so these outlive it as sessions
  with no team rather than going with it.
  """
  @spec count_for_team(Team.t()) :: non_neg_integer()
  def count_for_team(%Team{id: team_id}) do
    Repo.aggregate(
      from(s in Session, where: s.team_id == ^team_id and s.state != "erased"),
      :count
    )
  end

  @doc """
  What a user may do with one session, or `nil` when they may not see it.

  Owner administers, collaborator steers, viewer watches. Team visibility gives observe,
  and control too when the team allows it — which is a team setting rather than a
  session one, because it is a statement about how a team works. Somebody both invited and
  a member of a team the session is given to holds the stronger of the two.
  """
  @spec role_for(User.t(), Session.t()) :: :admin | :control | :observe | nil
  def role_for(%User{} = user, %Session{} = session) do
    cond do
      session.owner_subject == user.subject ->
        :admin

      others_alone?(session, user) ->
        nil

      true ->
        acl = Repo.get_by(ACL, session_id: session.id, subject: user.subject)
        invited = acl && ACL.scope(acl.role)
        team = if session.visibility == "team", do: team_role(user, session)
        stronger(invited, team)
    end
  end

  # A run that used one person's connection is that person's, whatever else names anybody.
  defp others_alone?(%Session{private_to: nil}, _user), do: false
  defp others_alone?(%Session{private_to: subject}, user), do: subject != user.subject

  @doc """
  What a user may do with each of these sessions, as `%{session_id => role}`: `role_for/2`'s
  answer for every one, in a number of queries that does not grow with the page.

  One ACL query over the page's ids, the user's team memberships once, and the teams the
  page is given to once, each through the ladder, rather than three queries a session.
  """
  @spec roles_for(User.t(), [Session.t()]) :: %{
          String.t() => :admin | :control | :observe | nil
        }
  def roles_for(%User{} = user, sessions) do
    others = Enum.reject(sessions, &(&1.owner_subject == user.subject))
    invited = invited_roles(user, others)
    teams = team_roles(user, others)

    Map.new(sessions, &{&1.id, page_role(&1, user, invited, teams)})
  end

  defp page_role(%Session{owner_subject: subject}, %User{subject: subject}, _invited, _teams),
    do: :admin

  defp page_role(%Session{private_to: to}, %User{subject: subject}, _invited, _teams)
       when is_binary(to) and to != subject,
       do: nil

  defp page_role(%Session{visibility: "team"} = session, _user, invited, teams),
    do: stronger(invited[session.id], teams[session.team_id])

  defp page_role(session, _user, invited, _teams), do: invited[session.id]

  defp invited_roles(_user, []), do: %{}

  defp invited_roles(user, sessions) do
    ids = Enum.map(sessions, & &1.id)

    from(a in ACL, where: a.subject == ^user.subject and a.session_id in ^ids)
    |> Repo.all()
    |> Map.new(&{&1.session_id, ACL.scope(&1.role)})
  end

  # The role each team on the page gives the user, for the teams they are in; a team absent
  # from the map gives them nothing, as `team_role/2` answers for a team they are not in or
  # one that is gone.
  defp team_roles(user, sessions) do
    on_page =
      sessions
      |> Enum.filter(&(&1.visibility == "team" and not is_nil(&1.team_id)))
      |> Enum.map(& &1.team_id)
      |> Enum.uniq()

    theirs = if on_page == [], do: [], else: member_team_ids(user)

    case Enum.filter(on_page, &(&1 in theirs)) do
      [] ->
        %{}

      ids ->
        from(t in Team, where: t.id in ^ids)
        |> Repo.all()
        |> Map.new(&{&1.id, team_gives(&1)})
    end
  end

  @ladder [nil, :observe, :control, :admin]

  defp stronger(a, b) do
    if Enum.find_index(@ladder, &(&1 == a)) >= Enum.find_index(@ladder, &(&1 == b)),
      do: a,
      else: b
  end

  defp team_role(user, session) do
    with team_id when not is_nil(team_id) <- session.team_id,
         %Team{} = team <- Repo.get(Team, team_id),
         true <- member?(user, team) do
      team_gives(team)
    else
      _ -> nil
    end
  end

  # Through the ladder, not off the column: a platform that has turned this off turns it
  # off for every team, and a team that has it on in its own row stops being able to steer
  # at the next request rather than at the next edit.
  defp team_gives(team),
    do: if(Ladder.resolve(team).members_may_control, do: :control, else: :observe)

  # A principal is a member of the team that owns it and of no other; a person is a
  # member of whatever the identity provider says.
  defp member?(%User{kind: "service", principal: %{team_id: team_id}}, team),
    do: team_id == team.id

  defp member?(%User{id: id}, team) when is_binary(id) do
    Repo.exists?(
      from(m in "memberships",
        join: l in "team_group_links",
        on: l.group_id == m.group_id,
        where: m.user_id == type(^id, :binary_id) and l.team_id == type(^team.id, :binary_id)
      )
    )
  end

  defp member?(_user, _team), do: false

  # -- the ACL ----------------------------------------------------------------

  @doc "Give `subject` `role` on a session, or change the role they hold."
  @spec grant_access(String.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, ACL.t()} | {:error, Ecto.Changeset.t()}
  def grant_access(session_id, subject, role, granted_by \\ nil) do
    attrs = %{
      session_id: session_id,
      subject: subject,
      role: role,
      granted_by: granted_by,
      granted_at: DateTime.utc_now()
    }

    (Repo.get_by(ACL, session_id: session_id, subject: subject) || %ACL{})
    |> ACL.changeset(attrs)
    |> Repo.insert_or_update()
  end

  @doc "Take `subject` off a session's ACL. A revoked collaborator's next command is refused."
  @spec revoke_access(String.t(), String.t()) :: :ok
  def revoke_access(session_id, subject) do
    Repo.delete_all(from(a in ACL, where: a.session_id == ^session_id and a.subject == ^subject))
    :ok
  end

  # -- shares -----------------------------------------------------------------

  @doc """
  Mint a capability over a session, and hand back the secret once.

  Once, because the plane keeps a salted digest and not the secret — the same shape a
  trigger key has, and for the same reason: a dump of this table is not a set of working
  links. Somebody who loses a share mints another and revokes the first, which is the
  behaviour to want anyway.

  The caller has already decided this is allowed. Everything here is the record of that
  decision and none of it is the decision itself.
  """
  @spec mint_share(String.t(), map()) :: {:ok, Share.t(), String.t()} | {:error, term()}
  def mint_share(session_id, attrs) do
    {id, secret, hash, salt} = mint_secret()

    %Share{}
    |> Share.changeset(
      Map.merge(attrs, %{
        id: id,
        session_id: session_id,
        secret_hash: hash,
        secret_salt: salt
      })
    )
    |> Repo.insert()
    |> case do
      {:ok, share} -> {:ok, share, secret}
      error -> error
    end
  end

  @doc """
  End one capability, leaving every other route to the session alone.

  The difference from `revoke_access/2` is the point of having both. Removing somebody
  from the ACL ends every way they had in; revoking a share ends this link and not their
  membership, not their team's visibility, and not another link they were sent.

  Idempotent: revoking a revoked share keeps the first revocation, because *when* it
  stopped working is a fact and the second attempt is somebody making sure.
  """
  @spec revoke_share(Share.t(), String.t(), String.t() | nil) :: {:ok, Share.t()}
  def revoke_share(%Share{revoked_at: at} = share, _by, _reason) when not is_nil(at),
    do: {:ok, share}

  def revoke_share(%Share{} = share, by, reason) do
    share
    |> Share.revoke_changeset(%{
      revoked_at: DateTime.utc_now(),
      revoked_by: by,
      revoked_reason: reason
    })
    |> Repo.update()
  end

  @doc "One share, by its public id."
  @spec get_share(String.t()) :: Share.t() | nil
  def get_share(id) when is_binary(id), do: Repo.get(Share, id)
  def get_share(_other), do: nil

  @doc "Every capability over a session, newest first, revoked and expired ones included."
  @spec shares_of(String.t()) :: [Share.t()]
  def shares_of(session_id) do
    Repo.all(
      from(s in Share, where: s.session_id == ^session_id, order_by: [desc: s.inserted_at])
    )
  end

  @doc """
  The share a secret opens, if it still opens one.

  What is asked of the share is only what is true of the share: unexpired, unrevoked, and
  — where it named somebody — presented by them. Nothing here re-derives the sharer's
  authority. That was settled at mint, and a link that quietly stopped working because
  somebody changed teams is not what anybody means by sending somebody a link.

  `opens` is asked of the share last, before it is counted as used: a refusal there, such
  as a session that is erased, leaves the share as it was.
  """
  @spec redeem_share(String.t(), String.t() | nil, (Share.t() -> :ok | {:error, term()})) ::
          {:ok, Share.t()}
          | {:error, :no_such_share | :expired | :revoked | :not_for_you | term()}
  def redeem_share(secret, subject \\ nil, opens \\ fn _share -> :ok end)

  def redeem_share(secret, subject, opens) when is_binary(secret) do
    now = DateTime.utc_now()

    with {:ok, share} <- share_for_secret(secret),
         :ok <- share_usable(share, now),
         :ok <- share_audience(share, subject),
         :ok <- opens.(share) do
      {:ok, mark_redeemed(share, now)}
    end
  end

  def redeem_share(_secret, _subject, _opens), do: {:error, :no_such_share}

  # The secret names its own share, so this is one indexed lookup rather than a scan of
  # every share in the deployment. The id is public — it is in `share_created` — and the
  # half after the dot is the part that has to be right; it is compared against a salted
  # digest, in constant time, and the id on its own opens nothing.
  defp share_for_secret(secret) do
    with ["tsh_" <> id, _presented] <- String.split(secret, ".", parts: 2),
         %Share{} = share <- Repo.get(Share, "shr_" <> id),
         true <- secret_matches?(share, secret) do
      {:ok, share}
    else
      _no -> {:error, :no_such_share}
    end
  end

  defp share_usable(%Share{revoked_at: at}, _now) when not is_nil(at), do: {:error, :revoked}

  defp share_usable(%Share{} = share, now) do
    if Share.live?(share, now), do: :ok, else: {:error, :expired}
  end

  # A share made out to somebody is theirs. One with no audience is a link, and was minted
  # by somebody who chose that.
  defp share_audience(%Share{audience: nil}, _subject), do: :ok
  defp share_audience(%Share{audience: subject}, subject), do: :ok
  defp share_audience(%Share{}, _other), do: {:error, :not_for_you}

  # What it has actually been used for, which is the question somebody asks before revoking
  # one: has anybody opened this, and when did they last.
  defp mark_redeemed(%Share{} = share, now) do
    {1, _updated} =
      Repo.update_all(
        from(s in Share, where: s.id == ^share.id),
        inc: [redeemed_count: 1],
        set: [last_redeemed_at: now, updated_at: now]
      )

    %{share | redeemed_count: share.redeemed_count + 1, last_redeemed_at: now}
  end

  # 256 bits after the id, URL-safe so it survives a chat window, a mail client and a
  # shell. Prefixed so a secret found in a log says what it is and what to revoke.
  defp mint_secret do
    id = 12 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    # A dot between the two halves, because base64url uses `-` and `_` and a separator that
    # can appear inside an id is a separator that splits the wrong id in half.
    secret =
      "tsh_" <>
        id <> "." <> (32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false))

    salt = 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    {"shr_" <> id, secret, secret_hash(salt, secret), salt}
  end

  defp secret_hash(salt, secret),
    do: Digest.sha256(salt <> secret)

  defp secret_matches?(%Share{secret_hash: hash, secret_salt: salt}, secret) do
    presented = secret_hash(salt, secret)
    byte_size(presented) == byte_size(hash) and :crypto.hash_equals(presented, hash)
  end
end
