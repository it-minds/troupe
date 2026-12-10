defmodule Troupe.Plane.Notifications do
  @moduledoc """
  What each person chose to be told about, and where (#1329): events by channel instances.

  **The events are a fixed list**, the five a client told of before there was a choice:
  `waiting` (an approval or a question waits for the person), `turn_ended` (a turn finished
  or failed), `loop_stopped`, `run_ended` (a run of a trigger that names the person ended
  well) and `run_failed` (one that failed), and since #1542 `feedback` (feedback the person
  sent was raised as an issue, or closed). **A choice names a channel instance** (#1345):
  the channels the plane delivers on, each by its name. The two built in are `app`, a
  client the person has open, told over their watch, and `push`, a browser of theirs told
  with the app closed (`Troupe.Plane.Push`); they are the two kinds of channel a choice
  named before, so every choice kept then means what it meant. Beside them are the webhook
  instances an administrator configured (#1346), the organisation's and those of the
  person's teams (`Troupe.Plane.Notifications.Instances`), and the person's own, at most
  three (#1347, `Troupe.Plane.Notifications.Own`).

  **A pair the person chose nothing for is the instance's default**: on for the two built
  in, so a person who chose nothing is told as before, and so is everybody on a plane
  rolled back to before the table; off for a webhook instance unless its administrator
  made it on, since a chat channel is somewhere other people read, and off for one of the
  person's own unless they made it on.

  **A choice only ever takes away from what may tell a person.** What may is decided
  elsewhere: a trigger's author names them in `notify` and sets `notify_on_end`; a pod
  session tells its owner. Here the person named says where they are told, for themselves
  alone; nothing here makes anything tell somebody it does not name, and nobody reads or
  sets another person's choices.

  **A handle** is what a person puts in a webhook instance's `{{handle}}`: how the chat
  tool behind it names them, so a team's channel can mention them. Theirs, per instance.

  The plane sends every one itself (`Troupe.Plane.Notifications.Events`), records each
  delivery (`Troupe.Plane.Notifications.Deliveries`) and asks `wanting/4` first. A client
  still says the three session events of the sessions on its own computer, by the
  computer's own choices. A change is told to the person's open clients on their watch
  (`notifications.changed`).
  """

  import Ecto.Query

  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Notifications.{Deliveries, Instance, Instances, Own, Preference, Webhook}
  alias Troupe.Plane.{Repo, Settings}
  alias Troupe.Protocol.Error

  @events ~w(waiting turn_ended loop_stopped run_ended run_failed feedback)
  @topic "notifications"

  @doc """
  Whether the plane offers and posts to webhook channels at all: the administrator's
  `chat_channels`, off until turned on (#1455). Off, no webhook instance is anybody's to
  choose or told anything, and the channels and the choices made for them are kept.
  """
  @spec chat_channels?() :: boolean()
  def chat_channels?, do: Settings.get("chat_channels") == true

  @doc "The events a person chooses among, in the order a client lists them."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc """
  The channel instances `user` may choose, by name: the two built in, `app` and `push`, the
  webhook instances of the organisation and of their teams, and their own; the two built in
  alone while chat channels are off.
  """
  @spec instances(User.t()) :: [String.t()]
  def instances(%User{} = user), do: names(webhooks(user))

  defp names(webhooks),
    do: Enum.map(Deliveries.built_in(), &elem(&1, 0)) ++ Enum.map(webhooks, & &1.name)

  defp webhook_names(user), do: Enum.map(webhooks(user), & &1.name)

  defp webhooks(user), do: if(chat_channels?(), do: Instances.for_person(user), else: [])

  @doc """
  What `me.notifications` answers: every event on every instance the person may choose,
  each on or off, the instance's default where the person chose nothing. `instances` names
  them; `kinds`, the same list, is the name a client from before instances reads.
  `webhooks` says each webhook instance: its name, its scope and team, whether it is gone,
  whether it is on by default, and the person's handle there; one of the person's own
  (`scope: person`) says too the name they gave it, its URL's host, its preset or template,
  why it is gone and its key's version. `own_most` is how many of their own they may have.
  Neither is there while chat channels are off (`chat_channels?/0`), nor any webhook instance.
  """
  @spec of(User.t()) :: map()
  def of(%User{id: user_id} = user) do
    chosen =
      Map.new(
        Repo.all(from(p in Preference, where: p.user_id == ^user_id)),
        &{{&1.event, &1.instance}, &1.enabled}
      )

    chat = chat_channels?()
    webhooks = if chat, do: Instances.for_person(user), else: []
    handles = Instances.handles(user_id)
    defaults = Map.new(Deliveries.built_in(), &{elem(&1, 0), true})
    defaults = Enum.reduce(webhooks, defaults, &Map.put(&2, &1.name, &1.default_on))
    instances = names(webhooks)

    answer = %{
      "instances" => instances,
      "kinds" => instances,
      "events" =>
        for event <- @events do
          %{
            "event" => event,
            "channels" =>
              Map.new(instances, &{&1, Map.get(chosen, {event, &1}, Map.fetch!(defaults, &1))})
          }
        end
    }

    if chat, do: Map.merge(answer, chat_fields(webhooks, handles)), else: answer
  end

  defp chat_fields(webhooks, handles) do
    %{
      "webhooks" =>
        Enum.map(webhooks, fn instance ->
          Map.merge(
            %{
              "name" => instance.name,
              "scope" => scope(instance),
              "team" => instance.team && instance.team.name,
              "state" => instance.state,
              "default_on" => instance.default_on,
              "handle" => Map.get(handles, instance.name)
            },
            own_fields(instance)
          )
        end),
      "own_most" => Own.most()
    }
  end

  defp scope(%Instance{user_id: owner}) when is_binary(owner), do: "person"
  defp scope(%Instance{team_id: team}) when is_binary(team), do: "team"
  defp scope(%Instance{}), do: "organisation"

  # What the owner alone reads of their own: never the URL beyond its host.
  defp own_fields(%Instance{user_id: nil}), do: %{}

  defp own_fields(%Instance{} = i) do
    %{
      "label" => Own.label(i.name),
      "host" => Instances.host(i.url),
      "preset" => i.preset,
      "template" => i.template,
      "gone_reason" => i.gone_reason,
      "key_version" => i.key_version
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

  @doc """
  Make or change one of `user`'s own webhook channels (`me.notifications.channel.put`):
  `{channel: {name, url, preset | template, default_on, secret}}`. Answers as `of/1` does,
  with `channel`, the row's name, `created`, and `secret` where a key was minted, which
  nothing shows again; and tells the person's open clients.
  """
  @spec put_channel(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def put_channel(%User{} = user, params) do
    with {:ok, instance, minted, created} <- Own.put(user, params["channel"]),
         {:ok, answer} <- changed(user) do
      # The key goes to the caller alone, never to the person's other clients.
      answer = Map.merge(answer, %{"channel" => instance.name, "created" => created})
      {:ok, if(minted, do: Map.put(answer, "secret", minted), else: answer)}
    end
  end

  @doc """
  Remove one of `user`'s own webhook channels (`me.notifications.channel.delete {name}`),
  with every choice and handle for it. Answers as `of/1` does.
  """
  @spec delete_channel(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def delete_channel(%User{} = user, params) do
    with {:ok, _instance} <- Own.delete(user, params["name"]), do: changed(user)
  end

  @doc """
  A sample on one of `user`'s own webhook channels (`me.notifications.channel.test`): sent
  to it, by `name`; or a `preset`'s or a `template`'s body alone, before it is saved.
  """
  @spec test_channel(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def test_channel(%User{} = user, params), do: Own.test(user, params)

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
