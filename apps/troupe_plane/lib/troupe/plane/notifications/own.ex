defmodule Troupe.Plane.Notifications.Own do
  @moduledoc """
  A person's own webhook channels (#1347): an incoming webhook in Slack, Teams or
  Rocket.Chat that posts to the person themselves, kept on the plane so it follows them to
  every client, and told their events alone.

  **An administrator's instance in every way but its scope.** The same fields but the team:
  a URL held to `notify_url`'s rules, a preset or a template held to the same placeholder
  rule (`Troupe.Plane.Notifications.Template.check/1`), whether it is on for an event the
  person chose nothing for, and a signing key minted and answered once, or pasted. A URL
  that answered 404 or 410 to every attempt is gone as an administrator's is, and a new
  URL clears it.

  **Named by the person, unique on the plane by a suffix.** The person gives a name (lower
  case, digits and hyphens, a letter first) unique among their own; the row's name, which a
  choice and a delivery name, is that and a dot and eight hex characters, which no
  administrator's name can be, so two people's `slack-dm` never meet. Either names it here.

  **At most three per person**; the fourth is refused with the limit.

  **Theirs alone.** Chosen, changed, tested and removed only by its owner; nobody else's
  listing holds it, an administrator's included, so its URL, which at the chat tools is the
  credential that posts there, is read by nobody but the owner, and then as its host.
  Removing it forgets every choice and handle for it and its key; the person's deliveries
  on it stay in their record. A person who is removed takes theirs with them.
  """

  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Notifications.{Instance, Instances, Template, Webhook}
  alias Troupe.Protocol.Error

  @most 3
  @keys ~w(name url preset template default_on secret)

  @doc "How many webhooks of their own a person may have."
  @spec most() :: pos_integer()
  def most, do: @most

  @doc "The name a person gave one of theirs: its row's name without the suffix."
  @spec label(String.t()) :: String.t()
  def label(name), do: name |> String.split(".", parts: 2) |> hd()

  @doc """
  Make one of the person's own, or change one: `channel` is `{name, url, preset |
  template, default_on, secret}`, `name` the person's name for it or its row's. Answers the
  instance, the minted key where one was minted, and whether it was made.
  """
  @spec put(User.t(), term()) ::
          {:ok, Instance.t(), String.t() | nil, boolean()} | {:error, Error.t()}
  def put(%User{} = user, channel) when is_map(channel) do
    channel = Map.new(channel, fn {key, value} -> {to_string(key), value} end)

    with :ok <- known(channel),
         {:ok, current} <- mine(user, channel["name"]) do
      if current, do: change(current, channel), else: make(user, channel)
    end
  end

  def put(_user, _channel),
    do: refused("channel", "is {name, url, preset or template, default_on, secret}")

  defp known(channel) do
    case Map.keys(channel) -- @keys do
      [] -> :ok
      ["team" | _] -> refused("team", "a webhook of your own is yours alone and has no team")
      [key | _] -> refused(key, "is not a field of a channel: #{Enum.join(@keys, ", ")}")
    end
  end

  defp make(user, channel) do
    with :ok <- room(user),
         {:ok, changes} <- read(channel, nil),
         :ok <- has_url(changes),
         changes = Map.merge(changes, %{name: suffixed(changes.name), user_id: user.id}),
         {:ok, instance, minted} <-
           keep(Instances.create(changes, channel["secret"], user.subject)) do
      {:ok, instance, minted, true}
    end
  end

  defp change(current, channel) do
    with :ok <- no_secret(channel),
         {:ok, changes} <- read(Map.delete(channel, "name"), current) do
      {:ok, instance} = Instances.change(current, changes)
      {:ok, instance, nil, false}
    end
  end

  defp room(user) do
    if length(Instances.own(user)) >= @most,
      do:
        refused(
          "channel",
          "you have #{@most} webhooks of your own, the most a person may have: remove one to add another"
        ),
      else: :ok
  end

  defp read(channel, current) do
    team = if current, do: :keep, else: nil

    case Instances.read(channel, current, team) do
      {:ok, changes} -> {:ok, changes}
      {:error, {field, reason}} -> refused(field, reason)
    end
  end

  defp suffixed(name),
    do: name <> "." <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

  defp has_url(%{url: url}) when is_binary(url), do: :ok
  defp has_url(_changes), do: refused("url", "is the webhook's URL, as the chat tool gave it")

  defp no_secret(%{"secret" => secret}) when not is_nil(secret),
    do:
      refused(
        "secret",
        "is set when a channel is made; remove it and add it again for a new key"
      )

  defp no_secret(_channel), do: :ok

  defp keep({:ok, instance, minted}), do: {:ok, instance, minted}

  defp keep({:error, {field, reason}}),
    do: {:error, Error.new(:unavailable, %{field: field, reason: reason})}

  @doc "Remove one of the person's own, by either of its names."
  @spec delete(User.t(), term()) :: {:ok, Instance.t()} | {:error, Error.t()}
  def delete(%User{} = user, name) do
    with {:ok, instance} <- fetch(user, name) do
      :ok = Instances.delete(instance)
      {:ok, instance}
    end
  end

  @doc """
  A sample in one of the person's own shapes: with `name`, sent to it once now, with the
  body and whether it was taken; with a `preset` or a `template`, the body alone, which is
  how a template is seen before it is saved.
  """
  @spec test(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def test(%User{} = user, %{"name" => name}) when is_binary(name) do
    with {:ok, instance} <- fetch(user, name) do
      {:ok,
       Webhook.test(instance, Webhook.person(user), Instances.handle(user.id, instance.name))}
    end
  end

  def test(%User{} = user, %{"preset" => preset}) when is_binary(preset) do
    if preset in Template.preset_names(),
      do: preview(Template.preset_text(preset), user, Template.escape(preset)),
      else: refused("preset", "is one of #{Enum.join(Template.preset_names(), ", ")}")
  end

  def test(%User{} = user, %{"template" => template}) when is_binary(template),
    do: preview(template, user, nil)

  def test(_user, _params),
    do: refused("name", "names your channel to test, or give a preset or a template instead")

  defp preview(template, user, escape) do
    case Webhook.preview(template, nil, Webhook.person(user), nil, escape) do
      {:ok, body} -> {:ok, %{"preview" => body, "delivered" => false, "reason" => nil}}
      {:error, reason} -> refused("template", reason)
    end
  end

  # -- whose ------------------------------------------------------------------------------

  defp fetch(user, name) do
    case mine(user, name) do
      {:ok, nil} -> {:error, Error.new(:not_found, %{channel: name})}
      other -> other
    end
  end

  # One of the person's own by its row's name or the name they gave it; `nil` where they
  # have none so named. Another person's is never found.
  defp mine(_user, name) when not is_binary(name),
    do: refused("name", "names the channel, such as slack-dm")

  defp mine(user, name) do
    {:ok, Enum.find(Instances.own(user), &(&1.name == name or label(&1.name) == name))}
  end

  defp refused(field, reason),
    do: {:error, Error.new(:invalid_params, %{field: field, reason: reason})}
end
