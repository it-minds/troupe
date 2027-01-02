defmodule Troupe.Plane.Notifications.Instances do
  @moduledoc """
  The webhook channel instances (#1346): kept, read, signed for and forgotten here, and
  delivered on by `Troupe.Plane.Notifications.Webhook`.

  **An instance is a row, not a module.** `{name, url, preset | template, scope}`, where the
  scope is the organisation or one team, and the administrator's `default_on`: whether a
  person who chose nothing is told on it, off unless they said so, since a chat channel is
  somewhere other people read.

  **Its URL is held to what a trigger's `notify_url` is** (`Troupe.Plane.Triggers.Notify`):
  absolute, http or https, not loopback, link-local or a cloud's metadata address, and on
  the deployment's egress allowlist; checked when saved and again at every send. A listing
  says the URL's host and never the rest: at Slack, Teams and Rocket.Chat the URL is itself
  the credential that posts to the channel.

  **Its signing key** is minted when it is made and answered once, or pasted where a relay
  issues its own (`whsec_` and base64, as Standard Webhooks spells it), and imported into
  OpenBao transit as `troupe-channel-<id>`, an HMAC key nobody can read back, as a trigger's
  signature secret is (`Troupe.Plane.TransitHmac`). An instance whose key transit will not
  take is not made. The row keeps the key's version, when it was set and by whom.

  **Gone.** A URL that answered 404 or 410 to every attempt of a delivery is gone: the
  instance is marked so, nothing more is tried on it, and a new URL clears it.

  **A person's own** (#1347) is a row like any other with `user_id` set: told only its
  owner's events, chosen only by them, and kept with `Troupe.Plane.Notifications.Own`. The
  administrator's listings here (`list/0`, `list_for/1`, `reaching/1`) never hold one.
  """

  import Ecto.Query

  alias Troupe.Plane.Identity
  alias Troupe.Plane.Identity.{Team, User}
  alias Troupe.Plane.Notifications.{Handle, Instance, Preference, Template}
  alias Troupe.Plane.{Repo, TransitHmac}
  alias Troupe.Plane.Triggers.{Notify, Signature}

  @scheme "standard_webhooks"
  @built_in ~w(app push)
  @name ~r/^[a-z][a-z0-9-]{0,39}$/
  @handle_bytes 200

  @doc "The transit key an instance signs with."
  @spec transit_name(Instance.t() | String.t()) :: String.t()
  def transit_name(%Instance{id: id}), do: transit_name(id)
  def transit_name(id) when is_binary(id), do: "troupe-channel-" <> id

  @doc "Every administrator's instance, by name, each with its team; no person's own."
  @spec list() :: [Instance.t()]
  def list,
    do: Repo.all(from(i in Instance, where: is_nil(i.user_id), order_by: i.name, preload: :team))

  @doc "The instances of one team, by name: administrators' and people's own are never a team's."
  @spec of_team(Team.t()) :: [Instance.t()]
  def of_team(%Team{id: id}),
    do: Repo.all(from(i in Instance, where: i.team_id == ^id, order_by: i.name, preload: :team))

  @doc "Those of `teams` and the organisation's, by name: what a team admin administers."
  @spec list_for([Team.t()]) :: [Instance.t()]
  def list_for(teams) do
    ids = Enum.map(teams, & &1.id)

    Repo.all(
      from(i in Instance,
        where: is_nil(i.user_id) and (is_nil(i.team_id) or i.team_id in ^ids),
        order_by: i.name,
        preload: :team
      )
    )
  end

  @doc "One instance by its name, with its team, or `nil`."
  @spec get(String.t()) :: Instance.t() | nil
  def get(name) when is_binary(name),
    do: Repo.one(from(i in Instance, where: i.name == ^name, preload: :team))

  def get(_name), do: nil

  @doc "Whether there is any instance: the grant that signs for them is needed once there is."
  @spec any?() :: boolean()
  def any?, do: Repo.exists?(Instance)

  @doc """
  The instances a person may choose: the organisation's and those of the teams they are
  in, by name, then their own, by name.
  """
  @spec for_person(User.t()) :: [Instance.t()]
  def for_person(%User{} = user), do: list_for(Identity.teams_for(user)) ++ own(user)

  @doc "A person's own instances, by name."
  @spec own(User.t()) :: [Instance.t()]
  def own(%User{id: user_id}) do
    Repo.all(from(i in Instance, where: i.user_id == ^user_id, order_by: i.name, preload: :team))
  end

  @doc """
  The own instances of the people `user_ids` that may be posted to: with a URL and not
  gone. Each is told its owner's events alone.
  """
  @spec own_reaching([String.t()]) :: [Instance.t()]
  def own_reaching([]), do: []

  def own_reaching(user_ids) do
    Repo.all(
      from(i in Instance,
        where: i.user_id in ^user_ids and i.state == "ok" and not is_nil(i.url),
        order_by: i.name,
        preload: :team
      )
    )
  end

  @doc """
  The instances an event of `team` (its name, or `nil`) is told on: the organisation's and
  that team's, with a URL and not gone.
  """
  @spec reaching(String.t() | nil) :: [Instance.t()]
  def reaching(team) do
    query =
      from(i in Instance,
        left_join: t in assoc(i, :team),
        where: is_nil(i.user_id) and i.state == "ok" and not is_nil(i.url),
        order_by: i.name,
        preload: [team: t]
      )

    query =
      if is_binary(team),
        do: where(query, [i, t], is_nil(i.team_id) or t.name == ^team),
        else: where(query, [i], is_nil(i.team_id))

    Repo.all(query)
  end

  # -- keeping one ------------------------------------------------------------------------

  @doc """
  What `attrs` would make of `instance` (`nil` for a new one), checked and written nowhere:
  the changes, or `{field, reason}`. `team` is the team already resolved, or `:keep`.
  """
  @spec read(map(), Instance.t() | nil, Team.t() | nil | :keep) ::
          {:ok, map()} | {:error, {String.t(), String.t()}}
  def read(attrs, instance, team) do
    with {:ok, name} <- name(attrs["name"], instance),
         {:ok, url} <- url(attrs, instance),
         {:ok, shape} <- shape(attrs, instance),
         {:ok, default_on} <- default_on(attrs, instance),
         {:ok, marks} <- marks(attrs, instance, shape) do
      changes = %{name: name, url: url, default_on: default_on} |> Map.merge(shape) |> Map.merge(marks)
      {:ok, with_team(changes, team)}
    end
  end

  # The two marks for posted content: the second only with the first, and turning the first
  # off turns it off. A template of its own without `{{summary}}` would drop the text, so such
  # a channel is not marked, and a marked one takes no such template.
  defp marks(attrs, instance, shape) do
    with {:ok, content} <- flag(attrs, "accepts_content", instance && instance.accepts_content),
         {:ok, sensitive} <-
           flag(attrs, "accepts_sensitive", instance && instance.accepts_sensitive),
         :ok <- with_content(attrs, content, sensitive),
         :ok <- takes_text(content, Map.get(shape, :template, instance && instance.template), attrs) do
      {:ok, %{accepts_content: content, accepts_sensitive: content and sensitive}}
    end
  end

  defp flag(attrs, key, current) do
    case Map.fetch(attrs, key) do
      {:ok, value} when is_boolean(value) -> {:ok, value}
      {:ok, _other} -> {:error, {key, "is true or false"}}
      :error -> {:ok, current == true}
    end
  end

  defp with_content(%{"accepts_sensitive" => true}, false, _sensitive),
    do: {:error, {"accepts_sensitive", "is only with accepts_content"}}

  defp with_content(_attrs, _content, _sensitive), do: :ok

  defp takes_text(true, template, attrs) when is_binary(template) do
    if String.contains?(template, "{{summary}}") do
      :ok
    else
      field = if Map.has_key?(attrs, "template"), do: "template", else: "accepts_content"

      {:error,
       {field,
        "the template has no {{summary}}, where a posted text goes, so it cannot accept content"}}
    end
  end

  defp takes_text(_content, _template, _attrs), do: :ok

  defp with_team(changes, :keep), do: changes
  defp with_team(changes, team), do: Map.put(changes, :team_id, team && team.id)

  defp name(_given, %Instance{name: name}), do: {:ok, name}

  defp name(name, nil) when is_binary(name) do
    cond do
      name in @built_in ->
        {:error, {"name", "#{name} is a channel every plane has built in; choose another name"}}

      Regex.match?(@name, name) ->
        {:ok, name}

      true ->
        {:error,
         {"name", "is lower-case letters, digits and hyphens, a letter first, at most 40"}}
    end
  end

  defp name(_name, nil), do: {:error, {"name", "names the channel, such as eng-teams"}}

  defp url(%{"url" => url}, _instance) when is_binary(url) and url != "" do
    case Notify.validate(url) do
      :ok -> {:ok, url}
      {:error, reason} -> {:error, {"url", reason}}
    end
  end

  defp url(%{"url" => _other}, _instance),
    do: {:error, {"url", "is the webhook's URL, as the chat tool gave it"}}

  defp url(_attrs, %Instance{url: url}), do: {:ok, url}
  defp url(_attrs, nil), do: {:ok, nil}

  # A preset by name, or a template of its own; one replaces the other. Neither, on a new
  # instance, is the default preset.
  defp shape(%{"preset" => preset, "template" => template}, _instance)
       when not is_nil(preset) and not is_nil(template),
       do: {:error, {"template", "an instance has a preset or a template of its own, not both"}}

  defp shape(%{"preset" => preset}, _instance) when is_binary(preset) do
    if preset in Template.preset_names(),
      do: {:ok, %{preset: preset, template: nil}},
      else: {:error, {"preset", "is one of #{Enum.join(Template.preset_names(), ", ")}"}}
  end

  defp shape(%{"template" => template}, _instance) when is_binary(template) do
    case Template.check(template) do
      :ok -> {:ok, %{preset: nil, template: template}}
      {:error, reason} -> {:error, {"template", reason}}
    end
  end

  defp shape(%{"preset" => other}, _instance) when not is_nil(other),
    do: {:error, {"preset", "is one of #{Enum.join(Template.preset_names(), ", ")}"}}

  defp shape(%{"template" => other}, _instance) when not is_nil(other),
    do: {:error, {"template", "is a JSON document, as text"}}

  defp shape(_attrs, nil), do: {:ok, %{preset: Template.default_preset(), template: nil}}
  defp shape(_attrs, %Instance{}), do: {:ok, %{}}

  defp default_on(%{"default_on" => value}, _instance) when is_boolean(value), do: {:ok, value}

  defp default_on(%{"default_on" => _other}, _instance),
    do: {:error, {"default_on", "is true or false"}}

  defp default_on(_attrs, %Instance{default_on: value}), do: {:ok, value}
  defp default_on(_attrs, nil), do: {:ok, false}

  @doc """
  Make an instance of `changes` (what `read/3` answered), with its signing key: `secret`
  where one was pasted, minted otherwise. Answers the instance and the minted secret, which
  nothing shows again, or `nil` where it was pasted. Nothing is made where transit will not
  take the key.
  """
  @spec create(map(), String.t() | nil, String.t(), keyword()) ::
          {:ok, Instance.t(), String.t() | nil} | {:error, {String.t(), String.t()}}
  def create(changes, secret, by, opts \\ []) do
    with {:ok, pasted} <- secret(secret),
         key = pasted || Signature.mint(@scheme),
         {:ok, instance} <- Repo.transaction(fn -> made(changes, by, key, opts) end) do
      {:ok, instance, if(pasted, do: nil, else: key)}
    end
  end

  defp made(changes, by, key, opts) do
    now = DateTime.utc_now()
    fields = %{id: Ecto.UUID.generate(), created_by: by, key_rotated_at: now, key_rotated_by: by}

    Instance
    |> struct(Map.merge(changes, fields))
    |> Repo.insert!()
    |> keyed(key, opts)
  end

  # The instance with its key in transit, or the transaction undone where transit refused it.
  defp keyed(instance, key, opts) do
    case Signature.store_as(transit_name(instance), @scheme, key, opts) do
      {:ok, version} ->
        instance
        |> Ecto.Changeset.change(key_version: version)
        |> Repo.update!()
        |> Repo.preload(:team, force: true)

      {:error, reason} ->
        Repo.rollback({"secret", refusal(reason)})
    end
  end

  @doc "Change `instance` as `changes` says. A new URL clears `gone`."
  @spec change(Instance.t(), map()) :: {:ok, Instance.t()}
  def change(%Instance{} = instance, changes) do
    changes =
      if Map.get(changes, :url, instance.url) != instance.url,
        do: Map.merge(changes, %{state: "ok", gone_reason: nil, gone_at: nil}),
        else: changes

    {:ok,
     instance
     |> Ecto.Changeset.change(changes)
     |> Repo.update!()
     |> Repo.preload(:team, force: true)}
  end

  @doc """
  A new signing key for `instance`: `secret` where one was pasted, minted otherwise, which
  is answered once. The old one stops signing at once.
  """
  @spec rotate_key(Instance.t(), String.t() | nil, String.t(), keyword()) ::
          {:ok, Instance.t(), String.t() | nil} | {:error, {String.t(), String.t()}}
  def rotate_key(%Instance{} = instance, secret, by, opts \\ []) do
    with {:ok, pasted} <- secret(secret),
         key = pasted || Signature.mint(@scheme),
         {:ok, version} <- stored(instance, key, opts) do
      {:ok, rotated} =
        change(instance, %{
          key_version: version,
          key_rotated_at: DateTime.utc_now(),
          key_rotated_by: by
        })

      {:ok, rotated, if(pasted, do: nil, else: key)}
    end
  end

  defp stored(instance, key, opts) do
    case Signature.store_as(transit_name(instance), @scheme, key, opts) do
      {:ok, version} -> {:ok, version}
      {:error, reason} -> {:error, {"secret", refusal(reason)}}
    end
  end

  defp secret(secret) do
    case Signature.check_secret(@scheme, secret, "secret") do
      {:ok, secret} -> {:ok, secret}
      {:error, reason} -> {:error, {"secret", reason}}
    end
  end

  defp refusal(reason) when is_binary(reason), do: reason

  defp refusal(reason),
    do:
      "OpenBao would not keep the signing key (#{inspect(reason)}): the plane's role needs " <>
        "the grant troupe-plane-trigger-signatures, which covers troupe-channel-* keys too"

  @doc """
  Forget `instance`: its row, every person's choice and handle for it, and its signing key
  in transit. Its deliveries stay in each person's record.
  """
  @spec delete(Instance.t(), keyword()) :: :ok
  def delete(%Instance{} = instance, opts \\ []) do
    Repo.transaction(fn ->
      Repo.delete_all(from(p in Preference, where: p.instance == ^instance.name))
      Repo.delete_all(from(h in Handle, where: h.instance == ^instance.name))
      Repo.delete!(instance)
    end)

    # A key left behind signs nothing: the row that named it is gone.
    _ = TransitHmac.destroy(transit_name(instance), opts)
    :ok
  end

  @doc "Mark the instance `name` gone, with the answer that made it so."
  @spec mark_gone(String.t(), String.t()) :: :ok
  def mark_gone(name, reason) do
    now = DateTime.utc_now()

    Repo.update_all(from(i in Instance, where: i.name == ^name and i.state == "ok"),
      set: [state: "gone", gone_reason: reason, gone_at: now, updated_at: now]
    )

    :ok
  end

  @doc """
  The template an instance posts: its own, or its preset's, which for a person with a
  `handle` may be the one that mentions them (the `teams` preset).
  """
  @spec template(Instance.t(), String.t() | nil) :: String.t()
  def template(instance, handle \\ nil)
  def template(%Instance{template: template}, _handle) when is_binary(template), do: template

  def template(%Instance{preset: preset}, handle),
    do: Template.preset_text(preset || Template.default_preset(), handle)

  @doc "The escape an instance's values are filled with: its preset's, none for a template of its own."
  @spec escape(Instance.t()) :: String.t() | nil
  def escape(%Instance{template: template}) when is_binary(template), do: nil
  def escape(%Instance{preset: preset}), do: Template.escape(preset || Template.default_preset())

  # -- a person's handle ------------------------------------------------------------------

  @doc "What `user_id` put in `{{handle}}` for the instance `name`, or `nil`."
  @spec handle(String.t(), String.t()) :: String.t() | nil
  def handle(user_id, name) do
    Repo.one(
      from(h in Handle, where: h.user_id == ^user_id and h.instance == ^name, select: h.handle)
    )
  end

  @doc "A person's handles, by instance."
  @spec handles(String.t()) :: %{String.t() => String.t()}
  def handles(user_id) do
    Map.new(
      Repo.all(from(h in Handle, where: h.user_id == ^user_id, select: {h.instance, h.handle}))
    )
  end

  @doc """
  Keep `user`'s handle for the instance `name`, one line of at most 200 bytes; an empty one
  or `nil` clears it.
  """
  @spec set_handle(User.t(), String.t(), term()) :: :ok | {:error, {String.t(), String.t()}}
  def set_handle(%User{id: user_id}, name, handle) when handle in [nil, ""] do
    Repo.delete_all(from(h in Handle, where: h.user_id == ^user_id and h.instance == ^name))
    :ok
  end

  def set_handle(%User{id: user_id}, name, handle) when is_binary(handle) do
    handle = String.trim(handle)

    cond do
      byte_size(handle) > @handle_bytes ->
        {:error, {"handle", "is at most #{@handle_bytes} bytes"}}

      String.contains?(handle, ["\n", "\r"]) ->
        {:error, {"handle", "is one line"}}

      true ->
        now = DateTime.utc_now()

        Repo.insert!(
          %Handle{user_id: user_id, instance: name, handle: handle},
          on_conflict: [set: [handle: handle, updated_at: now]],
          conflict_target: [:user_id, :instance]
        )

        :ok
    end
  end

  def set_handle(_user, _name, _handle), do: {:error, {"handle", "is text, or null to clear it"}}

  # -- as answered ------------------------------------------------------------------------

  @doc """
  An instance as a listing says it: never its URL beyond the host, never its key beyond
  the version.
  """
  @spec json(Instance.t()) :: map()
  def json(%Instance{} = i) do
    %{
      "name" => i.name,
      "scope" => if(i.team_id, do: "team", else: "organisation"),
      "team" => i.team && i.team.name,
      "host" => host(i.url),
      "has_url" => is_binary(i.url),
      "preset" => i.preset,
      "template" => i.template,
      "default_on" => i.default_on,
      "accepts_content" => i.accepts_content,
      "accepts_sensitive" => i.accepts_sensitive,
      "state" => i.state,
      "gone_reason" => i.gone_reason,
      "gone_at" => i.gone_at && DateTime.to_iso8601(i.gone_at),
      "key" => %{
        "version" => i.key_version,
        "rotated_at" => i.key_rotated_at && DateTime.to_iso8601(i.key_rotated_at),
        "rotated_by" => i.key_rotated_by
      },
      "created_by" => i.created_by,
      "updated_at" => DateTime.to_iso8601(i.updated_at)
    }
  end

  @doc "The host of a URL, or `nil`."
  @spec host(String.t() | nil) :: String.t() | nil
  def host(url) when is_binary(url), do: URI.parse(url).host
  def host(_url), do: nil
end
