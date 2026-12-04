defmodule Troupe.Plane.Fleet.History do
  @moduledoc """
  How each profile's pods were used, a minute at a time, for the days the setting
  `fleet_history_days` keeps (thirty unless an administrator sets another).

  The plane knew all of it at every moment and kept none of it, so a ceiling, a size class
  or a node pool could only be set from what was running when somebody looked. A row a
  profile a minute now holds its pods, the places they had, its sessions running, waiting
  and with a turn running, and its ceiling; what the scaler asked for and from what
  (sessions per pod, warm pods), how often it scaled up or down; how many sessions started
  and how long they took, those that waited for a place apart, and how many were refused
  at the ceiling. A row a pod a minute holds its sessions, its turns, and its memory, CPU
  and disk as its heartbeat said. `admin.fleet.history` reads them.

  **No person, session or team is in a row**: a profile's name, a pod's name, numbers. A
  record of who worked when would be a different thing, and not one anybody asked for.

  ## Most seen in the minute

  The scaler samples every tick, four times a minute, and a sample never lowers a figure
  the minute already holds: each is the most seen in that minute. A peak shorter than a
  tick is missed; a count of sessions is right to the tick. What happened rather than what
  was (a start, a wait, a refusal, a scale) is counted into the minute it happened in, by
  whichever replica saw it, as an increment, so two replicas never undo each other and a
  scaler that moved replicas keeps counting into the same row.

  ## Kept for a period

  An hourly pass (`History.Sweep`) deletes what is past the period. A profile is about
  1,440 rows a day and a pod as many: thirty days of ten profiles with three pods each is
  about 1.7 million small rows, which the minute indexes keep cheap to read and to delete.
  """

  import Ecto.Query

  alias Troupe.Plane.{Fleet, Repo, Settings}
  alias Troupe.Plane.Fleet.History.{Minute, PodMinute}
  alias Troupe.Plane.Fleet.Profile
  alias Troupe.Plane.Sessions.Session

  require Logger

  # The statuses of a session whose turn is running: the model thinking or a tool acting.
  # One waiting for a person's answer holds its turn and spends nothing while it does.
  @turning ~w(thinking acting)

  # At most this many points in an answer: a day is one a minute, thirty days one every
  # half hour.
  @points 1_440

  @doc "The minute `at` falls in."
  @spec minute(DateTime.t()) :: DateTime.t()
  def minute(%DateTime{} = at), do: %{DateTime.truncate(at, :second) | second: 0}

  @doc "How many days a minute is kept: the setting `fleet_history_days`."
  @spec kept_days() :: pos_integer()
  def kept_days, do: Settings.get("fleet_history_days")

  # -- writing ----------------------------------------------------------------

  @doc """
  One sample of a profile, as the scaler's tick saw it: `plan` is `Scaler.plan/2`'s answer,
  `wanted` the pods it asked for and `scaled` `:up`, `:down` or `nil` for whether that
  changed the count. Writes the profile's minute and each of its live pods' minutes.
  """
  @spec sample(Profile.t(), map(), non_neg_integer(), :up | :down | nil, DateTime.t()) :: :ok
  def sample(%Profile{name: name} = profile, plan, wanted, scaled, now \\ DateTime.utc_now()) do
    minute = minute(now)
    room = Fleet.room(name, profile)
    live = Enum.filter(room.workers, &(&1.healthy and not MapSet.member?(room.gone, &1.id)))
    turns = turns_by_pod(name)

    row = %{
      profile: name,
      minute: minute,
      pods: small(length(live)),
      wanted: small(wanted),
      capacity: room.capacity,
      active: plan.active,
      pending: plan.pending,
      turns: turns |> Map.values() |> Enum.sum(),
      ceiling: plan.max_sessions,
      per_pod: small(plan.sessions_per_worker),
      warm: small(plan.warm),
      scale_ups: if(scaled == :up, do: 1, else: 0),
      scale_downs: if(scaled == :down, do: 1, else: 0)
    }

    Repo.insert_all(Minute, [row],
      conflict_target: [:profile, :minute],
      on_conflict:
        from(m in Minute,
          update: [
            set: [
              pods: fragment("GREATEST(?, EXCLUDED.pods)", m.pods),
              capacity: fragment("GREATEST(?, EXCLUDED.capacity)", m.capacity),
              active: fragment("GREATEST(?, EXCLUDED.active)", m.active),
              pending: fragment("GREATEST(?, EXCLUDED.pending)", m.pending),
              turns: fragment("GREATEST(?, EXCLUDED.turns)", m.turns),
              wanted: fragment("EXCLUDED.wanted"),
              ceiling: fragment("EXCLUDED.ceiling"),
              per_pod: fragment("EXCLUDED.per_pod"),
              warm: fragment("EXCLUDED.warm"),
              scale_ups: fragment("? + EXCLUDED.scale_ups", m.scale_ups),
              scale_downs: fragment("? + EXCLUDED.scale_downs", m.scale_downs)
            ]
          ]
        )
    )

    pods(name, minute, live, turns)
  end

  defp pods(_name, _minute, [], _turns), do: :ok

  defp pods(name, minute, live, turns) do
    rows =
      Enum.map(live, fn worker ->
        %{
          profile: name,
          pod: worker.pod_name,
          minute: minute,
          sessions: small(worker.active_sessions),
          turns: small(Map.get(turns, worker.id, 0)),
          memory_bytes: worker.memory_bytes,
          cpu_millicores: worker.cpu_millicores,
          disk_used_bytes: worker.disk_used_bytes
        }
      end)

    Repo.insert_all(PodMinute, rows,
      conflict_target: [:profile, :minute, :pod],
      on_conflict:
        from(p in PodMinute,
          update: [
            set: [
              sessions: fragment("GREATEST(?, EXCLUDED.sessions)", p.sessions),
              turns: fragment("GREATEST(?, EXCLUDED.turns)", p.turns),
              memory_bytes: fragment("GREATEST(?, EXCLUDED.memory_bytes)", p.memory_bytes),
              cpu_millicores: fragment("GREATEST(?, EXCLUDED.cpu_millicores)", p.cpu_millicores),
              disk_used_bytes:
                fragment("GREATEST(?, EXCLUDED.disk_used_bytes)", p.disk_used_bytes)
            ]
          ]
        )
    )

    :ok
  end

  # A pod's sessions with a turn running, by worker id.
  defp turns_by_pod(name) do
    Repo.all(
      from(s in Session,
        where:
          s.profile == ^name and s.state == "active" and s.status in @turning and
            not is_nil(s.worker_id),
        group_by: s.worker_id,
        select: {s.worker_id, count(s.id)}
      )
    )
    |> Map.new()
  end

  @doc """
  A session is running on a pod: `since` is when it was asked for (created or woken), and
  `waited` whether it had to wait for a place, rather than being placed at once and waiting
  only for its pod to start it.
  """
  @spec started(String.t(), DateTime.t() | nil, boolean(), DateTime.t()) :: :ok
  def started(profile, since, waited, now \\ DateTime.utc_now())

  def started(profile, %DateTime{} = since, waited, now) when is_binary(profile) do
    ms = min(max(DateTime.diff(now, since, :millisecond), 0), 2_147_483_647)

    if waited do
      count_in(
        %{profile: profile, minute: minute(now), waits: 1, wait_ms: ms, wait_ms_max: ms},
        from(m in Minute,
          update: [
            inc: [waits: 1, wait_ms: ^ms],
            set: [wait_ms_max: fragment("GREATEST(?, ?)", m.wait_ms_max, ^ms)]
          ]
        )
      )
    else
      count_in(
        %{profile: profile, minute: minute(now), starts: 1, start_ms: ms, start_ms_max: ms},
        from(m in Minute,
          update: [
            inc: [starts: 1, start_ms: ^ms],
            set: [start_ms_max: fragment("GREATEST(?, ?)", m.start_ms_max, ^ms)]
          ]
        )
      )
    end
  end

  def started(_profile, _since, _waited, _now), do: :ok

  @doc "A session was refused because its profile is at the ceiling an administrator set."
  @spec refused(String.t(), DateTime.t()) :: :ok
  def refused(profile, now \\ DateTime.utc_now()) when is_binary(profile) do
    count_in(%{profile: profile, minute: minute(now), refused: 1}, inc: [refused: 1])
  end

  # Added into the minute's row, which is made where it is not there yet. On the path of a
  # create or a wake, so a failure is said and swallowed: a session is never refused for
  # the sake of its profile's record.
  defp count_in(row, on_conflict) do
    Repo.insert_all(Minute, [row], conflict_target: [:profile, :minute], on_conflict: on_conflict)
    :ok
  rescue
    exception ->
      Logger.warning(
        "troupe plane: could not count into #{row.profile}'s minute: #{Exception.message(exception)}"
      )

      :ok
  end

  defp small(n) when is_integer(n), do: min(max(n, 0), 32_767)
  defp small(_none), do: nil

  # -- the pass ---------------------------------------------------------------

  @doc "Delete every minute older than the period, and say how many rows went."
  @spec sweep(DateTime.t()) :: non_neg_integer()
  def sweep(now \\ DateTime.utc_now()) do
    cutoff = now |> DateTime.add(-kept_days() * 86_400, :second) |> minute()
    {profiles, _} = Repo.delete_all(from(m in Minute, where: m.minute < ^cutoff))
    {pods, _} = Repo.delete_all(from(p in PodMinute, where: p.minute < ^cutoff))
    profiles + pods
  end

  # -- reading ----------------------------------------------------------------

  @doc """
  A profile's record from `from` to `to`: the minutes, gathered into steps so that no
  answer has more than #{@points} points; what the whole period comes to; and what a pod's
  memory and CPU were with each number of sessions on it.
  """
  @spec read(String.t(), DateTime.t(), DateTime.t()) :: map()
  def read(name, %DateTime{} = from, %DateTime{} = to) do
    from = minute(from)
    to = minute(to)
    span = max(div(DateTime.diff(to, from, :second), 60), 1)
    step = max(div(span + @points - 1, @points), 1)

    %{
      profile: name,
      from: from,
      to: to,
      step_minutes: step,
      kept_days: kept_days(),
      minutes: steps(name, from, to, step),
      summary: summary(name, from, to),
      by_sessions: by_sessions(name, from, to)
    }
  end

  defp in_range(query, name, from, to) do
    from(m in query, where: m.profile == ^name and m.minute >= ^from and m.minute < ^to)
  end

  defp steps(name, from, to, step) do
    seconds = step * 60

    Minute
    |> in_range(name, from, to)
    |> group_by([m], selected_as(:bucket))
    |> order_by([m], selected_as(:bucket))
    |> select([m], %{
      bucket:
        selected_as(
          fragment("floor(extract(epoch from ?) / ?)::bigint", m.minute, ^seconds),
          :bucket
        ),
      minutes: count(),
      pods: max(m.pods),
      wanted: max(m.wanted),
      capacity: max(m.capacity),
      active: max(m.active),
      pending: max(m.pending),
      turns: max(m.turns),
      ceiling: max(m.ceiling),
      scale_ups: fragment("sum(?)::bigint", m.scale_ups),
      scale_downs: fragment("sum(?)::bigint", m.scale_downs),
      waits: fragment("sum(?)::bigint", m.waits),
      wait_ms_max: max(m.wait_ms_max),
      refused: fragment("sum(?)::bigint", m.refused)
    })
    |> Repo.all()
    |> Enum.map(fn row ->
      row |> Map.delete(:bucket) |> Map.put(:at, DateTime.from_unix!(row.bucket * seconds))
    end)
  end

  defp summary(name, from, to) do
    totals =
      Minute
      |> in_range(name, from, to)
      |> select([m], %{
        minutes: count(),
        peak_active: max(m.active),
        typical_active: fragment("percentile_disc(0.5) WITHIN GROUP (ORDER BY ?)", m.active),
        peak_turns: max(m.turns),
        typical_turns: fragment("percentile_disc(0.5) WITHIN GROUP (ORDER BY ?)", m.turns),
        peak_pods: max(m.pods),
        at_ceiling:
          fragment(
            "count(*) FILTER (WHERE ? IS NOT NULL AND ? + ? >= ?)",
            m.ceiling,
            m.active,
            m.pending,
            m.ceiling
          ),
        pod_minutes: fragment("coalesce(sum(?), 0)::bigint", m.pods),
        session_minutes: fragment("coalesce(sum(?), 0)::bigint", m.active),
        turn_minutes: fragment("coalesce(sum(?), 0)::bigint", m.turns),
        place_minutes: fragment("coalesce(sum(?), 0)::bigint", m.capacity),
        scale_ups: fragment("coalesce(sum(?), 0)::bigint", m.scale_ups),
        scale_downs: fragment("coalesce(sum(?), 0)::bigint", m.scale_downs),
        starts: fragment("coalesce(sum(?), 0)::bigint", m.starts),
        start_ms: fragment("coalesce(sum(?), 0)::bigint", m.start_ms),
        start_ms_max: max(m.start_ms_max),
        waits: fragment("coalesce(sum(?), 0)::bigint", m.waits),
        wait_ms: fragment("coalesce(sum(?), 0)::bigint", m.wait_ms),
        wait_ms_max: max(m.wait_ms_max),
        refused: fragment("coalesce(sum(?), 0)::bigint", m.refused)
      })
      |> Repo.one()

    %{
      minutes: totals.minutes,
      peak_active: totals.peak_active || 0,
      typical_active: totals.typical_active || 0,
      peak_turns: totals.peak_turns || 0,
      typical_turns: totals.typical_turns || 0,
      peak_pods: totals.peak_pods || 0,
      minutes_at_ceiling: totals.at_ceiling,
      pod_hours: hours(totals.pod_minutes),
      session_hours: hours(totals.session_minutes),
      turn_hours: hours(totals.turn_minutes),
      fill: share(totals.session_minutes, totals.place_minutes),
      scale_ups: totals.scale_ups,
      scale_downs: totals.scale_downs,
      starts: totals.starts,
      start_ms_typical: average(totals.start_ms, totals.starts),
      start_ms_max: totals.start_ms_max || 0,
      waits: totals.waits,
      wait_ms_typical: average(totals.wait_ms, totals.waits),
      wait_ms_max: totals.wait_ms_max || 0,
      refused: totals.refused
    }
  end

  defp by_sessions(name, from, to) do
    PodMinute
    |> in_range(name, from, to)
    |> group_by([p], p.sessions)
    |> order_by([p], p.sessions)
    |> select([p], %{
      sessions: p.sessions,
      pod_minutes: count(),
      memory_bytes_peak: max(p.memory_bytes),
      memory_bytes_typical:
        fragment("percentile_disc(0.5) WITHIN GROUP (ORDER BY ?)", p.memory_bytes),
      cpu_millicores_peak: max(p.cpu_millicores),
      cpu_millicores_typical:
        fragment("percentile_disc(0.5) WITHIN GROUP (ORDER BY ?)", p.cpu_millicores)
    })
    |> Repo.all()
  end

  defp hours(minutes), do: Float.round(minutes / 60, 1)

  defp share(_part, whole) when whole in [0, nil], do: nil
  defp share(part, whole), do: Float.round(part / whole, 3)

  defp average(_sum, count) when count in [0, nil], do: nil
  defp average(sum, count), do: div(sum, count)
end
