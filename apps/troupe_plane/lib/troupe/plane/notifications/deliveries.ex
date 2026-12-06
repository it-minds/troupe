defmodule Troupe.Plane.Notifications.Deliveries do
  @moduledoc """
  Every notification the plane sends goes through here (#1345): to each person named, on
  each channel instance they are told on, one recorded delivery each.

  **The instances** are the two built in, `app` and `push`, each on until the person turns
  it off, and the webhook instances an administrator configured (#1346), each off until
  the person turns it on unless the administrator made it on by default
  (`Troupe.Plane.Notifications.Instances`). A webhook instance of a team is told the
  events of that team's sessions and runs; the organisation's, everybody's; a person's own
  (#1347), that person's alone; one that is gone, or has no URL yet, nothing.

  **Recorded before it is tried.** A row in `notification_deliveries` per occurrence of an
  event, person and instance, keyed by the occurrence's `id`, which stays the same across
  retries and across a pod reporting the same thing twice: a second report of an
  occurrence already recorded is dropped, so nobody is told one thing twice on one channel.
  A row is made only where the instance reaches the person at all
  (`c:Troupe.Plane.Notifications.Channel.reaches?/1`).

  **Tried off the caller's path**, in a task of its own: the session or the run that is
  told of never waits on a channel. Each channel is reached through
  `Troupe.Plane.Notifications.Channel`, and the plane owns what its answer means: three
  attempts for a retry, a backoff between them (`:notification_backoff_ms`, ten seconds,
  then three times that, or longer where the far end asked for longer), and the terminal
  state, `delivered`, `undelivered` with the last reason, or `gone`. A channel that raises
  is a retry, never the caller's failure.

  A delivery whose plane stopped between two attempts would stay `pending` for good, so the
  scheduler's tick (`end_stale/1`, on every tick and so soon after a start) ends one no
  attempt has touched for ten minutes (`:notification_stale_ms`), longer than the backoff
  and the longest wait a far end may ask for, as `undelivered` with a reason that says the
  plane stopped before it was sent. It is not tried again: a retry is not safe on a channel
  that does not take the delivery's `id` as its own, and the person's record says so
  honestly instead.

  **The person's own record.** `of/2` answers `me.notifications.deliveries`: their last
  deliveries per instance, newest first, with the state and the reason. Nobody reads
  another person's, an administrator included.
  """

  import Ecto.Query

  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Notifications
  alias Troupe.Plane.Notifications.{App, Delivery, Instances, Webhook}
  alias Troupe.Plane.{Push, Repo}
  alias Troupe.Protocol.Error

  require Logger

  @attempts 3
  @backoff_ms 10_000
  @stale_ms 600_000
  @tasks Troupe.Plane.Notifications.Tasks

  # How many of a person's deliveries `of/2` lists per instance, unless asked for fewer.
  @listed 20
  @listed_most 50

  @doc "The two built-in channel instances, by name, each with the module that delivers on it."
  @spec built_in() :: [{String.t(), module()}]
  def built_in, do: [{"app", App}, {"push", Push}]

  @doc """
  Tell `subjects` of the event `payload` is (`Troupe.Plane.Notifications.Events` builds
  it): on each instance, those who are told there, never a principal. Records a delivery
  for each and returns at once; the attempts happen in tasks of their own.
  """
  @spec tell(map(), [String.t()]) :: :ok
  def tell(%{"id" => key, "event" => event} = payload, subjects) do
    people = subjects |> Enum.uniq() |> Enum.reject(&principal?/1)
    ids = user_ids(people)

    for {instance, channel, default, owner} <- instances(payload["team"], Map.values(ids)),
        subject <- Notifications.wanting(owned(people, owner, ids), event, instance, default),
        user_id <- [Map.get(ids, subject)],
        user_id != nil,
        channel.reaches?(subject),
        {:ok, delivery} <- [record(user_id, key, instance, payload)] do
      start(fn -> attempt(delivery, channel, subject, payload, 1) end)
    end

    :ok
  end

  # The built-in two, on unless turned off; the webhook instances an event of `team`
  # reaches, each with its administrator's default; and the own instances of the people
  # told, each for its owner alone.
  # None of the webhook instances while chat channels are off: nothing is recorded or posted.
  defp instances(team, user_ids) do
    Enum.map(built_in(), fn {name, channel} -> {name, channel, true, nil} end) ++
      if Notifications.chat_channels?(), do: webhook_instances(team, user_ids), else: []
  end

  defp webhook_instances(team, user_ids) do
    Enum.map(Instances.reaching(team), &{&1.name, Webhook, &1.default_on, nil}) ++
      Enum.map(Instances.own_reaching(user_ids), &{&1.name, Webhook, &1.default_on, &1.user_id})
  end

  # Those of `people` an instance may tell: all of them, or its owner alone.
  defp owned(people, nil, _ids), do: people
  defp owned(people, owner, ids), do: Enum.filter(people, &(Map.get(ids, &1) == owner))

  @doc """
  What `me.notifications.deliveries` answers: the person's last deliveries on each
  instance, newest first, `limit` per instance (twenty, at most fifty).
  """
  @spec of(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def of(%User{id: user_id} = user, params \\ %{}) do
    with {:ok, limit} <- limit(params["limit"]) do
      instances = Notifications.instances(user)

      told =
        Repo.all(
          from(d in Delivery, where: d.user_id == ^user_id, distinct: true, select: d.instance)
        )

      rows =
        for instance <- Enum.uniq(instances ++ told),
            delivery <-
              Repo.all(
                from(d in Delivery,
                  where: d.user_id == ^user_id and d.instance == ^instance,
                  order_by: [desc: d.inserted_at],
                  limit: ^limit
                )
              ),
            do: delivery

      listed =
        rows
        |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
        |> Enum.map(&json/1)

      {:ok, %{"instances" => instances, "deliveries" => listed}}
    end
  end

  @doc """
  End the deliveries left `pending` that no attempt has touched since before `now` less the
  stale period: the task that made them died with the plane or its node. Each is
  `undelivered`, its reason saying so. Answers how many there were.
  """
  @spec end_stale(DateTime.t()) :: non_neg_integer()
  def end_stale(now \\ DateTime.utc_now()) do
    stale = Application.get_env(:troupe_plane, :notification_stale_ms, @stale_ms)
    cutoff = DateTime.add(now, -stale, :millisecond)

    {count, _} =
      Repo.update_all(
        from(d in Delivery, where: d.state == "pending" and d.updated_at < ^cutoff),
        set: [
          state: "undelivered",
          last_error: "the plane stopped before this was sent, and it is not tried again",
          updated_at: now
        ]
      )

    if count > 0 do
      Logger.info("troupe plane: #{count} notification(s) left pending by a stop were ended")
    end

    count
  end

  # -- recording ------------------------------------------------------------------------

  # The row, or nothing where this occurrence is already recorded for this person and
  # instance: the unique index decides, so two replicas told the same thing record it once.
  defp record(user_id, key, instance, payload) do
    now = DateTime.utc_now()

    row = %{
      id: Ecto.UUID.generate(),
      user_id: user_id,
      key: key,
      event: payload["event"],
      instance: instance,
      session_id: payload["session_id"],
      team: payload["team"],
      payload: Map.drop(payload, ["run"]),
      state: "pending",
      attempts: 0,
      inserted_at: now,
      updated_at: now
    }

    case Repo.insert_all(Delivery, [row],
           on_conflict: :nothing,
           conflict_target: [:key, :user_id, :instance],
           returning: true
         ) do
      {1, [delivery]} -> {:ok, delivery}
      {0, _none} -> :already
    end
  end

  # -- attempting -----------------------------------------------------------------------

  # `gone_each` is whether every attempt before this one said the far end is gone.
  defp attempt(delivery, channel, subject, payload, n, gone_each \\ true) do
    case try_once(channel, subject, delivery.instance, payload) do
      :ok ->
        finish(delivery, n, "delivered", nil)

      {:error, :gone} ->
        finish(delivery, n, "gone", "it is no longer there to tell")

      {:error, :retry} ->
        again(delivery, {channel, subject, payload}, n, "no answer", false, nil)

      {:error, {:retry, reason}} ->
        again(delivery, {channel, subject, payload}, n, said(reason), false, nil)

      {:error, {:retry, reason, opts}} when is_list(opts) ->
        gone = gone_each and opts[:gone] == true
        again(delivery, {channel, subject, payload}, n, said(reason), gone, opts[:after_ms])

      {:error, reason} ->
        finish(delivery, n, "undelivered", said(reason))
    end
  end

  # The last attempt: undelivered, or gone where the far end said on every attempt that it
  # no longer exists, which the channel is told so it tries there no more.
  defp again(delivery, {channel, _subject, _payload}, n, reason, gone, _after_ms)
       when n >= @attempts do
    if gone do
      if function_exported?(channel, :gone, 2), do: channel.gone(delivery.instance, reason)
      finish(delivery, n, "gone", "#{reason} to every attempt: the channel is marked gone")
    else
      finish(delivery, n, "undelivered", reason)
    end
  end

  defp again(delivery, {channel, subject, payload}, n, reason, gone, after_ms) do
    Repo.update_all(from(d in Delivery, where: d.id == ^delivery.id),
      set: [attempts: n, last_error: reason, updated_at: DateTime.utc_now()]
    )

    Process.sleep(max(backoff(n), after_ms || 0))
    attempt(delivery, channel, subject, payload, n + 1, gone)
  end

  # A channel fails open: one that raises or exits is a retry, never the caller's failure.
  defp try_once(channel, subject, instance, payload) do
    channel.deliver(subject, instance, payload)
  rescue
    error -> {:error, {:retry, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:retry, "the channel stopped: #{inspect(reason)}"}}
  end

  defp finish(delivery, n, state, reason) do
    now = DateTime.utc_now()

    Repo.update_all(from(d in Delivery, where: d.id == ^delivery.id),
      set: [
        state: state,
        attempts: n,
        last_error: reason,
        delivered_at: if(state == "delivered", do: now),
        updated_at: now
      ]
    )

    if state == "undelivered" do
      Logger.info(
        "troupe plane: #{delivery.event} not delivered on #{delivery.instance}: #{reason}"
      )
    end

    :ok
  end

  # Ten seconds, then thirty: a person who opens the app within the minute is told.
  defp backoff(n) do
    base = Application.get_env(:troupe_plane, :notification_backoff_ms, @backoff_ms)
    base * Integer.pow(3, n - 1)
  end

  defp said(reason) when is_binary(reason), do: reason
  defp said(reason), do: inspect(reason)

  # -- the rest -------------------------------------------------------------------------

  defp principal?(subject), do: String.starts_with?(subject, "svc:")

  defp user_ids([]), do: %{}

  defp user_ids(subjects) do
    Map.new(Repo.all(from(u in User, where: u.subject in ^subjects, select: {u.subject, u.id})))
  end

  defp json(%Delivery{} = d) do
    %{
      "id" => d.id,
      "event" => d.event,
      "instance" => d.instance,
      "state" => d.state,
      "attempts" => d.attempts,
      "reason" => d.last_error,
      "session_id" => d.session_id,
      "team" => d.team,
      "trigger" => d.payload["trigger"],
      "at" => DateTime.to_iso8601(d.inserted_at),
      "updated_at" => DateTime.to_iso8601(d.updated_at)
    }
  end

  defp limit(nil), do: {:ok, @listed}

  defp limit(n) when is_integer(n) and n > 0, do: {:ok, min(n, @listed_most)}

  defp limit(_n),
    do:
      {:error,
       Error.new(:invalid_params, %{
         field: "limit",
         reason: "is a positive integer, at most #{@listed_most}"
       })}

  # Supervised where the plane runs one; a test that starts no application gets a task of
  # its own, which is the same work without the supervisor.
  defp start(fun) do
    case Process.whereis(@tasks) do
      nil -> Task.start(fun)
      _supervisor -> Task.Supervisor.start_child(@tasks, fun)
    end
  end
end
