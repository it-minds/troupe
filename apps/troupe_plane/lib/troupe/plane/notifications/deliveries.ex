defmodule Troupe.Plane.Notifications.Deliveries do
  @moduledoc """
  Every notification the plane sends goes through here (#1345): to each person named, on
  each channel instance they did not turn the event off on, one recorded delivery each.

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
  then three times that), and the terminal state, `delivered`, `undelivered` with the last
  reason, or `gone`. A channel that raises is a retry, never the caller's failure.

  A delivery whose plane stopped between two attempts stays `pending`, which is what a
  person's list then says of it: the plane does not know.

  **The person's own record.** `of/2` answers `me.notifications.deliveries`: their last
  deliveries per instance, newest first, with the state and the reason. Nobody reads
  another person's, an administrator included.
  """

  import Ecto.Query

  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Notifications
  alias Troupe.Plane.Notifications.{App, Delivery}
  alias Troupe.Plane.{Push, Repo}
  alias Troupe.Protocol.Error

  require Logger

  @attempts 3
  @backoff_ms 10_000
  @tasks Troupe.Plane.Notifications.Tasks

  # How many of a person's deliveries `of/2` lists per instance, unless asked for fewer.
  @listed 20
  @listed_most 50

  @doc "The channel instances there are, by name, each with the module that delivers on it."
  @spec channels() :: [{String.t(), module()}]
  def channels, do: [{"app", App}, {"push", Push}]

  @doc """
  Tell `subjects` of the event `payload` is (`Troupe.Plane.Notifications.Events` builds
  it): on each instance, those who did not turn it off there, never a principal. Records a
  delivery for each and returns at once; the attempts happen in tasks of their own.
  """
  @spec tell(map(), [String.t()]) :: :ok
  def tell(%{"id" => key, "event" => event} = payload, subjects) do
    people = subjects |> Enum.uniq() |> Enum.reject(&principal?/1)
    ids = user_ids(people)

    for {instance, channel} <- channels(),
        subject <- Notifications.wanting(people, event, instance),
        user_id <- [Map.get(ids, subject)],
        user_id != nil,
        channel.reaches?(subject),
        {:ok, delivery} <- [record(user_id, key, instance, payload)] do
      start(fn -> attempt(delivery, channel, subject, payload, 1) end)
    end

    :ok
  end

  @doc """
  What `me.notifications.deliveries` answers: the person's last deliveries on each
  instance, newest first, `limit` per instance (twenty, at most fifty).
  """
  @spec of(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def of(%User{id: user_id}, params \\ %{}) do
    with {:ok, limit} <- limit(params["limit"]) do
      rows =
        for {instance, _channel} <- channels(),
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

      {:ok, %{"instances" => Enum.map(channels(), &elem(&1, 0)), "deliveries" => listed}}
    end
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

  defp attempt(delivery, channel, subject, payload, n) do
    case try_once(channel, subject, delivery.instance, payload) do
      :ok ->
        finish(delivery, n, "delivered", nil)

      {:error, :gone} ->
        finish(delivery, n, "gone", "their end of #{delivery.instance} is gone")

      {:error, :retry} ->
        again(delivery, channel, subject, payload, n, "no answer")

      {:error, {:retry, reason}} ->
        again(delivery, channel, subject, payload, n, said(reason))

      {:error, reason} ->
        finish(delivery, n, "undelivered", said(reason))
    end
  end

  defp again(delivery, _channel, _subject, _payload, n, reason) when n >= @attempts,
    do: finish(delivery, n, "undelivered", reason)

  defp again(delivery, channel, subject, payload, n, reason) do
    Repo.update_all(from(d in Delivery, where: d.id == ^delivery.id),
      set: [attempts: n, last_error: reason, updated_at: DateTime.utc_now()]
    )

    Process.sleep(backoff(n))
    attempt(delivery, channel, subject, payload, n + 1)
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
