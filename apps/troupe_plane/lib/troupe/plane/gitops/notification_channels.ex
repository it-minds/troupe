defmodule Troupe.Plane.Gitops.NotificationChannels do
  @moduledoc """
  `NotificationChannel` resources, read into the webhook channel instances
  (`Troupe.Plane.Notifications.Instances`) on a plane in gitops mode (#1346), the way the
  triggers are.

  ## One resource per instance, named as it is

  An instance's name is unique on the plane and a resource's within its namespace, so the
  resource's `metadata.name` is the instance's.

  | instance | resource |
  | --- | --- |
  | `name` | `metadata.name` |
  | `team` | `spec.team`, the organisation's where absent |
  | `preset` | `spec.preset`, `troupe` where neither it nor a template is given |
  | `template` | `spec.template`, a JSON object as text |
  | `default_on` | `spec.defaultOn`, `false` where absent |
  | `accepts_content` | `spec.acceptsContent`, `false` where absent |
  | `accepts_sensitive` | `spec.acceptsSensitive`, `false` where absent |

  A field the resource leaves out is its default, not what the row said before.

  ## What stays the plane's

  The URL and the signing key, which no resource holds: at Slack, Teams and Rocket.Chat the
  URL is itself the credential that posts to the channel, and the key is in OpenBao transit.
  The URL is set with `admin.notification.channel.put` naming only it, and until it is the
  instance posts nothing and the pass reports it (`no_url`). The key is minted when the
  pass makes the instance, and shown by nobody: `admin.notification.channel.key.rotate`
  mints one that is answered once, or takes one pasted, for a relay that checks it.

  ## The checks

  `admin.notification.channel.put`'s, asked without writing: the name, the preset or the
  template held to the template rule, a team the plane has. A key of the spec the kind has
  not got is refused, `url` and `secret` with the reason. A new resource that fails gets no
  instance; a changed one leaves the instance as the last version that passed.

  A resource that goes takes its instance with it, every person's choice and handle for it
  and its key, as `admin.notification.channel.delete` does. An instance made before the
  plane read the cluster is reported `missing` and goes on posting.
  """

  @behaviour Troupe.Plane.Gitops

  alias Troupe.Plane.{Audit, Gitops, Identity, Provision}
  alias Troupe.Plane.Notifications.{Instance, Instances}

  require Logger

  @kind "NotificationChannel"
  @actor "system:gitops"
  @spec_keys ~w(team preset template defaultOn acceptsContent acceptsSensitive)

  @impl Gitops
  def kind, do: @kind

  @impl Gitops
  def api_version, do: "troupe.dev/v1alpha1"

  @impl Gitops
  def rows, do: Map.new(Instances.list(), &{&1.name, &1})

  @impl Gitops
  def context, do: %{teams: Map.new(Identity.list_teams(), &{&1.name, &1})}

  # -- reading one ------------------------------------------------------------------------

  @impl Gitops
  def read(resource, context) do
    name = get_in(resource, ["metadata", "name"])
    spec = resource["spec"] || %{}

    with [] <- unknown(spec),
         {:ok, team} <- team(spec["team"], context),
         {:ok, changes} <- changes(name, spec, team) do
      {:ok, %{changes: changes, generation: get_in(resource, ["metadata", "generation"])}}
    else
      reasons when is_list(reasons) -> {:error, reasons}
      {:error, reason} -> {:error, [reason]}
    end
  end

  defp unknown(spec) do
    for key <- Map.keys(spec) -- @spec_keys do
      case key do
        "url" ->
          "spec.url is not a field of a NotificationChannel: the URL is the credential that " <>
            "posts to the channel, so no repository holds it; set it with " <>
            "admin.notification.channel.put naming only the url"

        "secret" ->
          "spec.secret is not a field of a NotificationChannel: the signing key is in " <>
            "OpenBao, set with admin.notification.channel.key.rotate"

        other ->
          "spec.#{other} is not a field of a NotificationChannel, which has " <>
            Enum.join(@spec_keys, ", ")
      end
    end
  end

  defp team(nil, _context), do: {:ok, nil}

  defp team(name, context) when is_binary(name) do
    case Map.fetch(context.teams, name) do
      {:ok, team} -> {:ok, team}
      :error -> {:error, "spec.team names #{name}, which this plane does not have"}
    end
  end

  defp team(_other, _context), do: {:error, "spec.team is a team's name"}

  # As `admin.notification.channel.put` reads a new instance, with the resource's fields:
  # one left out is its default, so the resource is the whole instance.
  defp changes(name, spec, team) do
    attrs =
      %{
        "name" => name,
        "default_on" => Map.get(spec, "defaultOn", false),
        "accepts_content" => Map.get(spec, "acceptsContent", false),
        "accepts_sensitive" => Map.get(spec, "acceptsSensitive", false)
      }
      |> put_shape(spec)

    case Instances.read(attrs, nil, team) do
      {:ok, changes} -> {:ok, Map.delete(changes, :url)}
      {:error, {field, reason}} -> {:error, "spec.#{spelled(field)}: #{reason}"}
    end
  end

  defp put_shape(attrs, %{"template" => template}), do: Map.put(attrs, "template", template)
  defp put_shape(attrs, %{"preset" => preset}), do: Map.put(attrs, "preset", preset)
  defp put_shape(attrs, _spec), do: attrs

  defp spelled("default_on"), do: "defaultOn"
  defp spelled("accepts_content"), do: "acceptsContent"
  defp spelled("accepts_sensitive"), do: "acceptsSensitive"
  defp spelled(field), do: field

  # -- writing one ------------------------------------------------------------------------

  @impl Gitops
  def take(name, %{changes: changes, generation: generation}, row, _resource) do
    changes = Map.put(changes, :resource_generation, generation)

    {state, instance} =
      case row do
        nil ->
          {:ok, made, _never_shown} = made(changes)
          {:created, made}

        %Instance{} ->
          {:ok, now} = Instances.change(row, Map.drop(changes, [:name]))
          {if(audited(row) == audited(now), do: :unchanged, else: :changed), now}
      end

    if state != :unchanged do
      {:ok, _} =
        Audit.record(
          @actor,
          "notification.channel.put",
          name,
          Audit.diff(audited(row), audited(instance))
        )

      Logger.info(
        "troupe plane: gitops: the notification channel #{name} " <>
          "#{if state == :created, do: "read from", else: "changed in"} the cluster, generation #{generation}"
      )
    end

    {state, no_url(instance)}
  end

  defp made(changes) do
    case Instances.create(changes, nil, @actor) do
      {:ok, instance, minted} ->
        {:ok, instance, minted}

      {:error, {_field, reason}} ->
        # Transit would not keep its key: the instance is not made, and the pass says why.
        raise reason
    end
  end

  defp no_url(%Instance{url: nil, name: name}) do
    {"no_url",
     [
       "the NotificationChannel #{name} has no URL, which no repository holds: it posts nothing " <>
         "until one is set with admin.notification.channel.put naming only the url"
     ]}
  end

  defp no_url(_instance), do: nil

  defp audited(nil), do: %{}

  defp audited(%Instance{} = i) do
    %{
      "preset" => i.preset,
      "template_bytes" => i.template && byte_size(i.template),
      "team_id" => i.team_id,
      "default_on" => i.default_on,
      "accepts_content" => i.accepts_content,
      "accepts_sensitive" => i.accepts_sensitive
    }
  end

  # -- an instance with no resource -------------------------------------------------------

  @impl Gitops
  def gone(%Instance{resource_generation: nil} = instance) do
    {:missing,
     [
       "the cluster has no NotificationChannel #{instance.name}, and the plane had it before it " <>
         "read the cluster, so it goes on posting: commit its manifest (admin.profiles.export " <>
         "has it), or remove it with admin.notification.channel.delete"
     ]}
  end

  def gone(%Instance{} = instance) do
    {:ok, _} =
      Audit.record(@actor, "notification.channel.delete", instance.name, audited(instance))

    :ok = Instances.delete(instance)

    Logger.warning(
      "troupe plane: gitops: the NotificationChannel #{instance.name} is gone from the cluster, " <>
        "and the channel with it, every person's choice for it and its key"
    )

    :removed
  end

  # -- bootstrapping a repository ---------------------------------------------------------

  @doc """
  Every instance as a repository would hold it, for `admin.profiles.export`, never its URL
  or its key.
  """
  @spec export() :: [map()]
  def export do
    for instance <- Instances.list() do
      notes = [
        "The channel's URL and signing key are not in this file and never are: the URL is",
        "the credential that posts to the channel. Set it with admin.notification.channel.put."
      ]

      %{
        name: instance.name,
        path: "notification-channels/#{instance.name}.yaml",
        notes: notes,
        yaml: Gitops.yaml(manifest(instance), notes)
      }
    end
  end

  @doc "An instance as a `NotificationChannel` resource."
  @spec manifest(Instance.t()) :: map()
  def manifest(%Instance{} = instance) do
    spec =
      %{
        "team" => instance.team && instance.team.name,
        "preset" => instance.preset,
        "template" => instance.template,
        "defaultOn" => instance.default_on || nil,
        "acceptsContent" => instance.accepts_content || nil,
        "acceptsSensitive" => instance.accepts_sensitive || nil
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

    %{
      "apiVersion" => api_version(),
      "kind" => @kind,
      "metadata" => %{"name" => instance.name, "namespace" => Provision.namespace()},
      "spec" => spec
    }
  end
end
