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
  named before, so every choice kept then means what it meant. Beside them are the webhook
  instances an administrator configured (#1346), the organisation's and those of the
  person's teams (`Troupe.Plane.Notifications.Instances`).

  **A pair the person chose nothing for is the instance's default**: on for the two built
  in, so a person who chose nothing is told as before, and so is everybody on a plane
  rolled back to before the table; off for a webhook instance unless its administrator
  made it on, since a chat channel is somewhere other people read.

  **A choice only ever takes away from what may tell a person.** What may is decided
  elsewhere: a trigger's author names them in `notify` and sets `notify_on_end`; a pod
  session tells its owner. Here the person named says where they are told, for themselves
  alone; nothing here makes anything tell somebody it does not name, and nobody reads or
  sets another person's choices.

  **A handle** is what a person puts in a webhook instance's `{{handle}}`: how the chat
  tool behind it names them, so a team's channel can mention them. Theirs, per instance.

  The plane sends all five itself (`Troupe.Plane.Notifications.Events`), records each
  delivery (`Troupe.Plane.Notifications.Deliveries`) and asks `wanting/4` first. A client
  still says the three session events of the sessions on its own computer, by the
  computer's own choices. A change is told to the person's open clients on their watch
  (`notifications.changed`).
  """

  import Ecto.Query

  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Notifications.{Deliveries, Instances, Preference, Webhook}
  alias Troupe.Plane.Repo
  alias Troupe.Protocol.Error

  @events ~w(waiting turn_ended loop_stopped run_ended run_failed)
  @topic "notifications"

  @doc "The events a person chooses among, in the order a client lists them."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc """
  The channel instances `user` may choose, by name: the two built in, `app` and `push`, and
  the webhook instances of the organisation and of their teams.
  """
  @spec instances(User.t()) :: [String.t()]
  def instances(%User{} = user), do: Enum.map(Deliveries.built_in(), &elem(&1, 0)) ++ webhook_names(user)

  defp webhook_names(user), do: Enum.map(Instances.for_person(user), & &1.name)

  @doc """
  What `me.notifications` answers: every event on every instance the person may choose,
  each on or off, the instance's default where the person chose nothing. `instances` names
  them; `kinds`, the same list, is the name a client from before instances reads.
  `webhooks` says each webhook instance: its name, its scope and team, whether it is gone,
  whether it is on by default, and the person's handle there.
  """
  @spec of(User.t()) :: map()
  def of(%User{id: user_id} = user) do
    chosen =
      Map.new(
        Repo.all(from(p in Preference, where: p.user_id == ^user_id)),
        &{{&1.event, &1.instance}, &1.enabled}
      )

    webhooks = Instances.for_person(user)
    handles = Instances.handles(user_id)
    defaults = Map.new(Deliveries.built_in(), &{elem(&1, 0), true})
    defaults = Enum.reduce(webhooks, defaults, &Map.put(&2, &1.name, &1.default_on))
    instances = instances(user)

    %{
      "instances" => instances,
      "kinds" => instances,
      "events" =>
        for event <- @events do
          %{
            "event" => event,
            "channels" =>
              Map.new(instances, &{&1, Map.get(chosen, {event, &1}, Map.fetch!(defaults, &1))})
          }
        end,
      "webhooks" =>
        Enum.map(webhooks, fn instance ->
          %{
            "name" => instance.name,
            "scope" => if(instance.team_id, do: "team", else: "organisation"),
            "team" => instance.team && instance.team.name,
            "state" => instance.state,
            "default_on" => instance.default_on,
            "handle" => Map.get(handles, instance.name)
          }
        end)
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
         {:ok, instance} <- instance(params, user),
         {:ok, enabled} <- boolean(params["enabled"]) do
      Repo.insert!(
        %Preference{user_id: user.id, event: event, instance: instance, enabled: enabled},
        on_conflict: [set: [enabled: enabled, updated_at: DateTime.utc_now()]],
        conflict_target: [:user_id, :event, :instance]
      )

      changed(user)
    end
  end

  @doc """
  Keep what `user` puts in `{{handle}}` on the webhook instance `instance`; an empty one
  clears it. Answers as `of/1` does, and tells the person's open clients.
  """
  @spec set_handle(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def set_handle(%User{} = user, params) do
    with {:ok, name} <- one_of(params, "instance", webhook_names(user)) do
      case Instances.set_handle(user, name, params["handle"]) do
        :ok -> changed(user)
        {:error, {field, reason}} -> refused(field, reason)
      end
    end
  end

  @doc """
  Send `user` a sample notification on the webhook instance `instance`, now, with their
  own name and handle: the body sent and whether it was taken, with the reason where not.
  Never retried, never recorded.
  """
  @spec test(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def test(%User{} = user, params) do
    with {:ok, name} <- one_of(params, "instance", webhook_names(user)) do
      {:ok,
       Webhook.test(Instances.get(name), Webhook.person(user), Instances.handle(user.id, name))}
    end
  end

  defp changed(user) do
    answer = of(user)

    Phoenix.PubSub.broadcast(
      Troupe.Plane.PubSub,
      @topic,
      {:notifications_changed, user.subject, answer}
    )

    {:ok, answer}
  end

  @doc """
  Hear a person's choices change: a watch subscribes, and is sent
  `{:notifications_changed, subject, answer}`, on every replica.
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Troupe.Plane.PubSub, @topic)

  @doc """
  Those of `subjects` who are told of `event` on `instance`, in the order given: where
  `default` is on, everybody but the ones who turned it off; where it is off, only the ones
  who turned it on. It never adds anybody `subjects` does not hold.
  """
  @spec wanting([String.t()], String.t(), String.t(), boolean()) :: [String.t()]
  def wanting(subjects, event, instance, default \\ true)

  def wanting([], _event, _instance, _default), do: []

  def wanting(subjects, event, instance, default) when event in @events do
    chose =
      Repo.all(
        from(p in Preference,
          join: u in User,
          on: u.id == p.user_id,
          where:
            u.subject in ^subjects and p.event == ^event and p.instance == ^instance and
              p.enabled == ^(not default),
          select: u.subject
        )
      )

    if default,
      do: Enum.reject(subjects, &(&1 in chose)),
      else: Enum.filter(subjects, &(&1 in chose))
  end

  @doc "Which event a run's ending is: `run_failed` for one that failed, `run_ended` otherwise."
  @spec run_event(map()) :: String.t()
  def run_event(%{"state" => "failed"}), do: "run_failed"
  def run_event(_ended), do: "run_ended"

  # The instance a choice names: `instance`, or `kind` as a client from before it says it.
  defp instance(%{"instance" => _named} = params, user),
    do: one_of(params, "instance", instances(user))

  defp instance(params, user), do: one_of(params, "kind", instances(user))

  defp one_of(_params, field, []),
    do: refused(field, "names a webhook channel you may choose, and there is none")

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
