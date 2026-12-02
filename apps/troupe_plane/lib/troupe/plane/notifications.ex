defmodule Troupe.Plane.Notifications do
  @moduledoc """
  What each person chose to be told about, and where (#1329): events by kinds of channel.

  **The events are a fixed list**, the five a client told of before there was a choice:
  `waiting` (an approval or a question waits for the person), `turn_ended` (a turn finished
  or failed), `loop_stopped`, `run_ended` (a run of a trigger that names the person ended
  well) and `run_failed` (one that failed). **The kinds are a closed list** of the channels
  there are: `app`, a client the person has open, told over their watch, and `push`, a
  browser of theirs told with the app closed (`Troupe.Plane.Push`).

  **Each pair is on until the person turns it off**, so a person who chose nothing is told
  as before, and so is everybody on a plane rolled back to before the table.

  **A choice only ever takes away.** What may tell a person is decided elsewhere: a
  trigger's author names them in `notify` and sets `notify_on_end`. Here the person named
  says whether they are told, for themselves alone; nothing here makes a trigger tell
  somebody it does not name, and nobody reads or sets another person's choices.

  The plane itself sends only a run's ending (`Troupe.Plane.Triggers.Notify.tell/3`, which
  asks `wanting/3`). The other three are a client's to say, of the sessions it reads; it
  asks `me.notifications` for the person's choices and honours them, so they follow the
  person to every client. A change is told to the person's open clients on their watch
  (`notifications.changed`).
  """

  import Ecto.Query

  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Notifications.Preference
  alias Troupe.Plane.Repo
  alias Troupe.Protocol.Error

  @events ~w(waiting turn_ended loop_stopped run_ended run_failed)
  @kinds ~w(app push)
  @topic "notifications"

  @doc "The events a person chooses among, in the order a client lists them."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc "The kinds of channel there are."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  What `me.notifications` answers: every event with every kind, each on or off, on where
  the person chose nothing.
  """
  @spec of(User.t()) :: map()
  def of(%User{id: user_id}) do
    chosen =
      Map.new(
        Repo.all(from(p in Preference, where: p.user_id == ^user_id)),
        &{{&1.event, &1.kind}, &1.enabled}
      )

    %{
      "kinds" => @kinds,
      "events" =>
        for event <- @events do
          %{
            "event" => event,
            "channels" => Map.new(@kinds, &{&1, Map.get(chosen, {event, &1}, true)})
          }
        end
    }
  end

  @doc """
  Keep one choice of `user`'s: `{event, kind, enabled}`. Answers as `of/1` does, and tells
  the person's open clients.
  """
  @spec set(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def set(%User{} = user, params) do
    with {:ok, event} <- one_of(params, "event", @events),
         {:ok, kind} <- one_of(params, "kind", @kinds),
         {:ok, enabled} <- boolean(params["enabled"]) do
      Repo.insert!(
        %Preference{user_id: user.id, event: event, kind: kind, enabled: enabled},
        on_conflict: [set: [enabled: enabled, updated_at: DateTime.utc_now()]],
        conflict_target: [:user_id, :event, :kind]
      )

      answer = of(user)

      Phoenix.PubSub.broadcast(
        Troupe.Plane.PubSub,
        @topic,
        {:notifications_changed, user.subject, answer}
      )

      {:ok, answer}
    end
  end

  @doc """
  Hear a person's choices change: a watch subscribes, and is sent
  `{:notifications_changed, subject, answer}`, on every replica.
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Troupe.Plane.PubSub, @topic)

  @doc """
  Those of `subjects` who are told of `event` on `kind`: everybody but the ones who turned
  it off, in the order given. It never adds anybody.
  """
  @spec wanting([String.t()], String.t(), String.t()) :: [String.t()]
  def wanting([], _event, _kind), do: []

  def wanting(subjects, event, kind) when event in @events and kind in @kinds do
    off =
      Repo.all(
        from(p in Preference,
          join: u in User,
          on: u.id == p.user_id,
          where:
            u.subject in ^subjects and p.event == ^event and p.kind == ^kind and
              p.enabled == false,
          select: u.subject
        )
      )

    Enum.reject(subjects, &(&1 in off))
  end

  @doc "Which event a run's ending is: `run_failed` for one that failed, `run_ended` otherwise."
  @spec run_event(map()) :: String.t()
  def run_event(%{"state" => "failed"}), do: "run_failed"
  def run_event(_ended), do: "run_ended"

  defp one_of(params, field, allowed) do
    case params[field] do
      value when is_binary(value) ->
        if value in allowed,
          do: {:ok, value},
          else: refused(field, "is one of #{Enum.join(allowed, ", ")}")

      _other ->
        refused(field, "is one of #{Enum.join(allowed, ", ")}")
    end
  end

  defp boolean(value) when is_boolean(value), do: {:ok, value}
  defp boolean(_value), do: refused("enabled", "is true or false")

  defp refused(field, reason),
    do: {:error, Error.new(:invalid_params, %{field: field, reason: reason})}
end
