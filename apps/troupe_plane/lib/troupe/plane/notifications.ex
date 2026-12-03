defmodule Troupe.Plane.Notifications do
  @moduledoc """
  What each person chose to be told about, and where (#1329): events by channel instances.

  **The events are a fixed list**, the five a client told of before there was a choice:
  `waiting` (an approval or a question waits for the person), `turn_ended` (a turn finished
  or failed), `loop_stopped`, `run_ended` (a run of a trigger that names the person ended
  well) and `run_failed` (one that failed). **A choice names a channel instance** (#1345):
  the channels the plane delivers on, each by its name. The two built in are `app`, a
  client the person has open, told over their watch, and `push`, a browser of theirs told
  with the app closed (`Troupe.Plane.Push`); they are the two kinds of channel a choice
  named before, so every choice kept then means what it meant.

  **Each pair is on until the person turns it off**, so a person who chose nothing is told
  as before, and so is everybody on a plane rolled back to before the table.

  **A choice only ever takes away.** What may tell a person is decided elsewhere: a
  trigger's author names them in `notify` and sets `notify_on_end`; a pod session tells
  its owner. Here the person named says whether they are told, for themselves alone;
  nothing here makes anything tell somebody it does not name, and nobody reads or sets
  another person's choices.

  The plane sends all five itself (`Troupe.Plane.Notifications.Events`), records each
  delivery (`Troupe.Plane.Notifications.Deliveries`) and asks `wanting/3` first. A client
  still says the three session events of the sessions on its own computer, by the
  computer's own choices. A change is told to the person's open clients on their watch
  (`notifications.changed`).
  """

  import Ecto.Query

  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Notifications.{Deliveries, Preference}
  alias Troupe.Plane.Repo
  alias Troupe.Protocol.Error

  @events ~w(waiting turn_ended loop_stopped run_ended run_failed)
  @topic "notifications"

  @doc "The events a person chooses among, in the order a client lists them."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc "The channel instances there are, by name: the two built in, `app` and `push`."
  @spec instances() :: [String.t()]
  def instances, do: Enum.map(Deliveries.channels(), &elem(&1, 0))

  @doc """
  What `me.notifications` answers: every event on every instance, each on or off, on where
  the person chose nothing. `instances` names them; `kinds`, the same list, is the name a
  client from before instances reads.
  """
  @spec of(User.t()) :: map()
  def of(%User{id: user_id}) do
    chosen =
      Map.new(
        Repo.all(from(p in Preference, where: p.user_id == ^user_id)),
        &{{&1.event, &1.instance}, &1.enabled}
      )

    instances = instances()

    %{
      "instances" => instances,
      "kinds" => instances,
      "events" =>
        for event <- @events do
          %{
            "event" => event,
            "channels" => Map.new(instances, &{&1, Map.get(chosen, {event, &1}, true)})
          }
        end
    }
  end

  @doc """
  Keep one choice of `user`'s: `{event, instance, enabled}`, the instance named as
  `instance`, or as `kind` by a client from before instances. Answers as `of/1` does, and
  tells the person's open clients.
  """
  @spec set(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def set(%User{} = user, params) do
    with {:ok, event} <- one_of(params, "event", @events),
         {:ok, instance} <- instance(params),
         {:ok, enabled} <- boolean(params["enabled"]) do
      Repo.insert!(
        %Preference{user_id: user.id, event: event, instance: instance, enabled: enabled},
        on_conflict: [set: [enabled: enabled, updated_at: DateTime.utc_now()]],
        conflict_target: [:user_id, :event, :instance]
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
  Those of `subjects` who are told of `event` on `instance`: everybody but the ones who
  turned it off, in the order given. It never adds anybody.
  """
  @spec wanting([String.t()], String.t(), String.t()) :: [String.t()]
  def wanting([], _event, _instance), do: []

  def wanting(subjects, event, instance) when event in @events do
    off =
      Repo.all(
        from(p in Preference,
          join: u in User,
          on: u.id == p.user_id,
          where:
            u.subject in ^subjects and p.event == ^event and p.instance == ^instance and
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

  # The instance a choice names: `instance`, or `kind` as a client from before it says it.
  defp instance(%{"instance" => _named} = params), do: one_of(params, "instance", instances())
  defp instance(params), do: one_of(params, "kind", instances())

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
