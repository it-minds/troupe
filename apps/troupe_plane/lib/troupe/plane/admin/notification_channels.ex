defmodule Troupe.Plane.Admin.NotificationChannels do
  @moduledoc """
  The administration of webhook channel instances (#1346), behind the `admin.notification.*`
  methods `Troupe.Plane.Admin` delegates here.

  **Who.** An instance of the organisation is a platform admin's; one of a team, that
  team's admins' and a platform admin's. A team admin lists their teams' instances and
  none other, and an instance they may not see is `not_found`, as a team is. An instance's
  scope is fixed when it is made.

  **Gitops.** On a plane in gitops mode the instances are `NotificationChannel` resources
  (`Troupe.Plane.Gitops.NotificationChannels`): making, changing and deleting one is a
  commit, and refused here as `managed_by_gitops`. What no repository holds is still set
  here: the URL, which at Slack, Teams and Rocket.Chat is the credential that posts to the
  channel, and the signing key. An instance the cluster has no resource for may be
  deleted.

  **Audited** as `notification.channel.put`, `.delete` and `.key.rotate`: what changed, the
  URL as its host and the key as whether one was minted, never either itself.
  """

  alias Troupe.Plane.{Audit, Gitops, Identity}
  alias Troupe.Plane.Notifications.{Instance, Instances, Template, Webhook}
  alias Troupe.Protocol.Error

  @kind "NotificationChannel"

  @put_keys ~w(name url preset template team default_on accepts_content accepts_sensitive secret)

  @doc "The keys `admin.notification.channel.put`'s `channel` takes."
  @spec put_keys() :: [String.t()]
  def put_keys, do: @put_keys

  @doc "The kind a gitops plane reads instances from."
  @spec kind() :: String.t()
  def kind, do: @kind

  @doc "The instances the actor administers, by name."
  @spec list(map()) :: {:ok, map()} | {:error, Error.t()}
  def list(actor) do
    with :ok <- admin(actor) do
      {:ok,
       %{
         "channels" => Enum.map(visible(actor), &Instances.json/1),
         "presets" => Template.preset_names(),
         "placeholders" => Template.placeholders(),
         "managed_by_gitops" => Gitops.enabled?()
       }}
    end
  end

  @doc """
  Make an instance, or change one: `channel` is `{name, url, preset | template, team,
  default_on, accepts_content, accepts_sensitive, secret}`. A new one is made with its signing key, minted and answered once as
  `secret`, or the one pasted.
  """
  @spec put(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def put(actor, channel) when is_map(channel) do
    channel = Map.new(channel, fn {key, value} -> {to_string(key), value} end)

    with :ok <- admin(actor),
         {:ok, current} <- existing(actor, channel["name"]) do
      if current, do: change(actor, current, channel), else: make(actor, channel)
    end
  end

  def put(_actor, _channel),
    do: refused("channel", "is {name, url, preset or template, team, default_on, accepts_content, accepts_sensitive, secret}")

  defp make(actor, channel) do
    with :ok <- writable(actor, nil, channel),
         {:ok, team} <- scope(actor, channel["team"]),
         {:ok, changes} <- read(channel, nil, team),
         :ok <- has_url(changes),
         {:ok, instance, minted} <-
           keep(Instances.create(changes, channel["secret"], actor.subject)) do
      record(actor, "notification.channel.put", instance, Audit.diff(%{}, audited(instance)), %{
        "__key_minted__" => minted != nil
      })

      {:ok, answer(instance) |> Map.put("created", true) |> secret(minted)}
    end
  end

  defp change(actor, current, channel) do
    with :ok <- writable(actor, current, channel),
         :ok <- same_scope(current, channel),
         :ok <- no_secret(channel),
         {:ok, changes} <- read(channel, current, :keep) do
      {:ok, instance} = Instances.change(current, changes)
      changes = Audit.diff(audited(current), audited(instance))
      if changes != %{}, do: record(actor, "notification.channel.put", instance, changes)
      {:ok, answer(instance) |> Map.merge(%{"created" => false, "changes" => changes})}
    end
  end

  defp read(channel, current, team) do
    case Instances.read(channel, current, team) do
      {:ok, changes} -> {:ok, changes}
      {:error, {field, reason}} -> refused(field, reason)
    end
  end

  defp keep({:ok, instance, minted}), do: {:ok, instance, minted}

  defp keep({:error, {field, reason}}),
    do: {:error, Error.new(:unavailable, %{field: field, reason: reason})}

  defp has_url(%{url: url}) when is_binary(url), do: :ok
  defp has_url(_changes), do: refused("url", "is the webhook's URL, as the chat tool gave it")

  defp same_scope(%Instance{} = current, %{"team" => team})
       when is_binary(team) or is_nil(team) do
    if (current.team && current.team.name) == team,
      do: :ok,
      else: refused("team", "an instance's scope is fixed: delete it and make it again")
  end

  defp same_scope(_current, _channel), do: :ok

  defp no_secret(%{"secret" => secret}) when not is_nil(secret),
    do:
      refused(
        "secret",
        "is set when an instance is made; rotate it with admin.notification.channel.key.rotate"
      )

  defp no_secret(_channel), do: :ok

  # A repository holds every instance on a gitops plane but its URL and key: those are set
  # here, and nothing else.
  defp writable(actor, current, channel) do
    cond do
      not Gitops.enabled?() ->
        :ok

      current != nil and Map.keys(channel) -- ["name", "url"] == [] ->
        :ok

      true ->
        detail = %{"outcome" => "refused", "reason" => "managed_by_gitops"}

        {:ok, _} =
          Audit.record(actor.subject, "notification.channel.put", channel["name"] || "", detail)

        {:error,
         Gitops.held(@kind, channel["name"] || "", fn where ->
           "this plane is in gitops mode: a notification channel is a #{@kind} resource a " <>
             "repository holds#{where}, and a change to one is a commit there; its url and " <>
             "its signing key, which no repository holds, are set here"
         end)}
    end
  end

  @doc "Forget an instance: its row, every person's choice and handle for it, and its key."
  @spec delete(map(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def delete(actor, name) do
    with :ok <- admin(actor),
         {:ok, instance} <- fetch(actor, name),
         :ok <- deletable(actor, instance) do
      :ok = Instances.delete(instance)

      record(actor, "notification.channel.delete", instance, %{
        "team" => instance.team && instance.team.name
      })

      {:ok, %{"name" => instance.name, "deleted" => true}}
    end
  end

  @doc """
  Forget every instance of `team` as `channel.delete` forgets one, key included, before the
  team's row goes (the database would delete the rows and leave their keys in OpenBao).
  Each is audited under `subject` as `notification.channel.delete` with the reason.
  """
  @spec delete_of_team(Troupe.Plane.Identity.Team.t(), String.t()) :: :ok
  def delete_of_team(team, subject) do
    for instance <- Instances.of_team(team) do
      :ok = Instances.delete(instance)

      {:ok, _} =
        Audit.record(subject, "notification.channel.delete", instance.name, %{
          "team" => team.name,
          "reason" => "team removed"
        })
    end

    :ok
  end

  defp deletable(actor, %Instance{resource_generation: generation} = instance)
       when not is_nil(generation) do
    if Gitops.enabled?() do
      detail = %{"outcome" => "refused", "reason" => "managed_by_gitops"}
      {:ok, _} = Audit.record(actor.subject, "notification.channel.delete", instance.name, detail)
      {:error, Gitops.held(@kind, instance.name)}
    else
      :ok
    end
  end

  defp deletable(_actor, _instance), do: :ok

  @doc """
  A new signing key for an instance: `secret` where one is pasted, minted and answered
  once otherwise. Works on a gitops plane too: no repository holds a key.
  """
  @spec rotate_key(map(), String.t(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def rotate_key(actor, name, secret \\ nil) do
    with :ok <- admin(actor),
         {:ok, instance} <- fetch(actor, name),
         {:ok, rotated, minted} <- keep(Instances.rotate_key(instance, secret, actor.subject)) do
      record(actor, "notification.channel.key.rotate", rotated, %{"minted" => minted != nil})
      {:ok, answer(rotated) |> secret(minted)}
    end
  end

  @doc """
  The sample event in an instance's shape, sent to its URL once unless `send` is false: the
  body, and whether it was taken. With a `preset` or a `template` instead of a `name`, the
  body alone, which is how a template is seen before it is saved.
  """
  @spec test(map(), String.t() | nil, String.t() | nil, String.t() | nil, boolean() | nil) ::
          {:ok, map()} | {:error, Error.t()}
  def test(actor, name, preset \\ nil, template \\ nil, send \\ nil)

  def test(actor, name, nil, nil, send) when is_binary(name) do
    with :ok <- admin(actor),
         {:ok, instance} <- fetch(actor, name) do
      person = actor_person(actor)

      if send == false do
        team = instance.team && instance.team.name
        preview(Instances.template(instance), team, person, Instances.escape(instance))
      else
        {:ok, Webhook.test(instance, person, nil)}
      end
    end
  end

  def test(actor, nil, preset, nil, _send) when is_binary(preset) do
    with :ok <- admin(actor) do
      if preset in Template.preset_names(),
        do:
          preview(Template.preset_text(preset), nil, actor_person(actor), Template.escape(preset)),
        else: refused("preset", "is one of #{Enum.join(Template.preset_names(), ", ")}")
    end
  end

  def test(actor, nil, nil, template, _send) when is_binary(template) do
    with :ok <- admin(actor), do: preview(template, nil, actor_person(actor), nil)
  end

  def test(_actor, _name, _preset, _template, _send),
    do: refused("name", "names the instance to test, or give a preset or a template instead")

  defp preview(template, team, person, escape) do
    case Webhook.preview(template, team, person, nil, escape) do
      {:ok, body} -> {:ok, %{"preview" => body, "delivered" => false, "reason" => nil}}
      {:error, reason} -> refused("template", reason)
    end
  end

  defp actor_person(actor) do
    case Identity.get_user(actor.subject) do
      nil -> nil
      user -> Webhook.person(user)
    end
  end

  @doc "The presets the plane ships: each one's name, title, format, date and template."
  @spec presets(map()) :: {:ok, map()} | {:error, Error.t()}
  def presets(actor) do
    with :ok <- admin(actor) do
      {:ok, %{"presets" => Template.presets(), "placeholders" => Template.placeholders()}}
    end
  end

  # -- who --------------------------------------------------------------------------------

  defp admin(%{role: role}) when role in [:platform_admin, :team_admin], do: :ok
  defp admin(_actor), do: {:error, Error.new(:forbidden, %{required_role: "team_admin"})}

  defp visible(%{role: :platform_admin}), do: Instances.list()

  defp visible(actor) do
    Instances.list() |> Enum.filter(&(&1.team && &1.team.name in actor.teams))
  end

  defp fetch(actor, name) do
    case existing(actor, name) do
      {:ok, nil} -> {:error, Error.new(:not_found, %{channel: name})}
      other -> other
    end
  end

  # The instance by name where the actor may see it; `nil` where there is none, and
  # not_found where there is one they may not see, so a team admin learns of no other.
  defp existing(_actor, name) when not is_binary(name),
    do: refused("name", "names the channel, such as eng-teams")

  defp existing(actor, name) do
    case Instances.get(name) do
      nil ->
        {:ok, nil}

      instance ->
        if Enum.any?(visible(actor), &(&1.id == instance.id)),
          do: {:ok, instance},
          else: {:error, Error.new(:not_found, %{channel: name})}
    end
  end

  # The team a new instance is of: none, the organisation's, for a platform admin; one the
  # actor administers otherwise.
  defp scope(%{role: :platform_admin}, nil), do: {:ok, nil}

  defp scope(_actor, nil),
    do:
      {:error,
       Error.new(:forbidden, %{
         required_role: "platform_admin",
         reason: "an instance of the organisation is a platform admin's; name your team"
       })}

  defp scope(actor, team) when is_binary(team) do
    with %{} = found <- Identity.get_team(team),
         true <- actor.role == :platform_admin or team in actor.teams do
      {:ok, found}
    else
      _no -> {:error, Error.new(:not_found, %{team: team})}
    end
  end

  defp scope(_actor, _team), do: refused("team", "is a team's name, or null for the organisation")

  # -- said -------------------------------------------------------------------------------

  defp answer(instance), do: %{"channel" => Instances.json(instance)}

  defp secret(answer, nil), do: answer
  defp secret(answer, minted), do: Map.put(answer, "secret", minted)

  defp audited(nil), do: %{}

  defp audited(%Instance{} = i) do
    %{
      "host" => Instances.host(i.url),
      "preset" => i.preset,
      "template_bytes" => i.template && byte_size(i.template),
      "team" => i.team && i.team.name,
      "default_on" => i.default_on,
      "accepts_content" => i.accepts_content,
      "accepts_sensitive" => i.accepts_sensitive,
      "state" => i.state
    }
  end

  defp record(actor, action, instance, detail, extra \\ %{}) do
    {:ok, _} = Audit.record(actor.subject, action, instance.name, Map.merge(detail, extra))
    :ok
  end

  defp refused(field, reason),
    do: {:error, Error.new(:invalid_params, %{field: field, reason: reason})}
end
