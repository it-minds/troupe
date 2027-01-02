defmodule Troupe.Plane.Triggers.Trigger do
  @moduledoc """
  A definition of work nobody starts by hand.

  What fires (`source`: a cron schedule, or a webhook an executor outside the plane
  terminates), as whom (`principal_id`), on which profile, with which prompt template
  and terms, and who is told. The plane stores it; the executor — Hatchet where it is
  deployed, the in-plane scheduler for cron where it is not — reads it when it fires.

  `concurrency` is the cap on live runs; a firing over it records a skipped run rather
  than a second session. `review` says whether a person is expected to close the loop,
  and `notify` who is granted collaborator on each run so that they can. `notify_url` is
  the other half of that: somebody else's system, told when a run ends. What may go in it
  is narrow on purpose — see `Troupe.Plane.Triggers.Notify`. `notify_on_end` tells the
  people in `notify` too, on their own clients.

  A webhook trigger whose source names a **GitHub repository** is the App's: GitHub's
  signed deliveries fire it (`Troupe.Plane.GitHub.Webhook`), on an issue's label or a
  member's command, and its sessions are created with that repository.

  A trigger may hold a **key of its own**, hashed as a principal's secret is, which is
  the whole of what `POST /trigger/<id>` accepts. A webhook trigger is made with one. It is narrower than any other
  credential the plane has: it fires this one trigger and does nothing else, which is
  what makes it the thing to give a CI job. The key is never readable after the rotation
  that minted it — the columns hold a hash and a salt, and neither reconstructs it.

  Beside the key, a webhook trigger may check a **sender's signature**
  (`Troupe.Plane.Triggers.Signature`): an issue tracker or a chat that signs its
  deliveries with an HMAC and sets no `Authorization` header fires it with that. The row
  holds the scheme and the header; the secret is in transit, and not here at all.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Troupe.Plane.GitHub.Issue
  alias Troupe.Plane.Triggers.{Cron, Notify, Source}
  alias Troupe.Protocol.Lifespan

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  # What is expected to fire it. Not the same question as how a given firing arrived —
  # that is the run's `source`, and a schedule trigger run by hand is still a `manual`
  # firing. `manual` here means nothing fires it automatically: it exists to be run by a
  # person, by the API or by an agent.
  @source_kinds ~w(schedule webhook manual)
  @visibilities ~w(private team)
  @reviews ~w(required none)

  # The zones a schedule may name, which are UTC's names and none at all.
  @utc [nil, "UTC", "Etc/UTC"]

  schema "triggers" do
    belongs_to(:team, Troupe.Plane.Identity.Team)
    field(:name, :string)
    belongs_to(:principal, Troupe.Plane.Identity.ServicePrincipal)
    field(:profile, :string)
    field(:agent, :string)
    field(:enabled, :boolean, default: true)
    field(:source, Source, default: %{})
    field(:prompt_template, :string, default: "")
    field(:terms, :map, default: %{})
    field(:visibility, :string, default: "team")
    # How long the sessions its runs make last: `throwaway` unless its owner asks for
    # `normal` or `persistent` (#1536), since a run is a piece of work with a record of its
    # own and not a session to keep. A trigger from before keeps the lifespan it has. A
    # throwaway run is not erased before somebody has reviewed it.
    field(:lifespan, :string, default: "throwaway")
    field(:review, :string, default: "required")
    field(:notify, {:array, :string}, default: [])
    field(:notify_url, :string)
    # Whether the people in `notify` are told on their own clients when a run ends (#1312).
    field(:notify_on_end, :boolean, default: false)
    field(:concurrency, :integer, default: 1)
    field(:last_fired_at, :utc_datetime_usec)
    field(:created_by, :string)
    # The servers acting as their person that its runs may ask to use, by name, sorted.
    # Naming them lends nothing: `connections_yes` is the owner's yes, and is not a part of
    # the trigger's document.
    field(:connections, {:array, :string}, default: [])
    # Who said yes, when, to which document (its revision's hash) and to which slot and
    # host of each server. Written by `yes_changeset/2` alone.
    field(:connections_yes, :map)

    # Never in `@fields`: a key is written by `Triggers.rotate_key/2` and by nothing
    # else, so a `trigger.put` that carried a `key_hash` — from a caller replaying a
    # listing, say — sets nothing.
    field(:key_hash, :string)
    field(:key_salt, :string)
    field(:key_rotated_at, :utc_datetime_usec)
    field(:key_rotated_by, :string)

    # A sender's signature, checked beside the key: the scheme and the header, and the
    # version of the transit key its secret is in, never the secret. Written by
    # `Triggers.rotate_signature/3` and `Triggers.drop_signature/1` alone, as the key is.
    field(:signature_scheme, :string)
    field(:signature_header, :string)
    field(:signature_version, :integer)
    field(:signature_rotated_at, :utc_datetime_usec)
    field(:signature_rotated_by, :string)

    # In GitOps mode, the generation of the `Trigger` resource this row was last read from
    # (Decision 737), and `nil` for a row no resource was ever read into. Not in `@fields`
    # either: the pass that reads the cluster writes it and nothing else does.
    field(:resource_generation, :integer)

    # In direct mode, the `Trigger` resource an administrator copied this row from and the
    # generation it had then, or `nil` for a row nobody copied. Written by a copy and by
    # nothing else: a console edit leaves them, which is how the row is known to differ.
    field(:copied_from, :string)
    field(:copied_generation, :integer)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @fields [
    :team_id,
    :name,
    :principal_id,
    :profile,
    :agent,
    :enabled,
    :source,
    :prompt_template,
    :terms,
    :visibility,
    :lifespan,
    :review,
    :notify,
    :notify_url,
    :notify_on_end,
    :concurrency,
    :last_fired_at,
    :created_by,
    :connections
  ]

  # As many as a run could use without being a different thing, and no longer a name than a
  # server has.
  @max_connections 16
  @max_connection_bytes 64

  @doc "Every kind of thing a trigger's document says is expected to fire it."
  @spec source_kinds() :: [String.t()]
  def source_kinds, do: @source_kinds

  @doc """
  Whether a source's zone is one this plane keeps: UTC, or none, which is UTC.

  Only a row saved before the zone was checked has another, and the scheduler does not
  fire it: at three in UTC it would run at the wrong hour, and there is no time zone
  database here to say when three in its zone is.
  """
  @spec utc?(map()) :: boolean()
  def utc?(source), do: source["tz"] in @utc

  @doc "Set or replace the trigger's own key. Separate from `changeset/2` on purpose."
  @spec key_changeset(t(), map()) :: Ecto.Changeset.t()
  def key_changeset(trigger, attrs) do
    cast(trigger, attrs, [:key_hash, :key_salt, :key_rotated_at, :key_rotated_by])
  end

  @doc "Set or remove the sender's signature a trigger checks. Separate, as the key's is."
  @spec signature_changeset(t(), map()) :: Ecto.Changeset.t()
  def signature_changeset(trigger, attrs) do
    cast(trigger, attrs, [
      :signature_scheme,
      :signature_header,
      :signature_version,
      :signature_rotated_at,
      :signature_rotated_by
    ])
  end

  @doc "Record the owner's yes to the connections, or take it back with `nil`."
  @spec yes_changeset(t() | Ecto.Changeset.t(), map() | nil) :: Ecto.Changeset.t()
  def yes_changeset(trigger, yes) do
    cast(trigger, %{connections_yes: yes}, [:connections_yes])
  end

  @doc "Record the generation of the resource a row was read from, in GitOps mode."
  @spec generation_changeset(t() | Ecto.Changeset.t(), integer() | nil) :: Ecto.Changeset.t()
  def generation_changeset(trigger, generation) do
    cast(trigger, %{resource_generation: generation}, [:resource_generation])
  end

  @doc "Record the resource a row was copied from, and its generation then, in direct mode."
  @spec copy_changeset(t() | Ecto.Changeset.t(), String.t(), integer() | nil) ::
          Ecto.Changeset.t()
  def copy_changeset(trigger, resource, generation) do
    cast(trigger, %{copied_from: resource, copied_generation: generation}, [
      :copied_from,
      :copied_generation
    ])
  end

  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(trigger, attrs) do
    trigger
    |> cast(attrs, @fields)
    |> validate_required([:team_id, :name, :principal_id, :profile, :source])
    |> validate_format(:name, ~r/^[a-z0-9][a-z0-9-]{0,62}$/,
      message: "is lowercase letters, digits and dashes"
    )
    |> validate_inclusion(:visibility, @visibilities)
    |> validate_inclusion(:lifespan, Lifespan.words(),
      message: "is throwaway, normal or persistent"
    )
    |> validate_inclusion(:review, @reviews)
    |> validate_number(:concurrency, greater_than: 0, less_than_or_equal_to: 100)
    |> validate_length(:prompt_template, max: 65_536)
    |> validate_notify_url()
    |> validate_source()
    |> validate_connections()
    |> unique_constraint([:team_id, :name])
  end

  # Names sorted and once each, so the same list in another order is the same document.
  defp validate_connections(changeset) do
    changeset =
      update_change(changeset, :connections, fn
        names when is_list(names) -> names |> Enum.uniq() |> Enum.sort()
        other -> other
      end)

    names = get_field(changeset, :connections) || []

    cond do
      length(names) > @max_connections ->
        add_error(changeset, :connections, "names at most #{@max_connections} servers")

      Enum.any?(names, &(&1 == "" or byte_size(&1) > @max_connection_bytes)) ->
        add_error(changeset, :connections, "are server names")

      true ->
        changeset
    end
  end

  # A schedule needs a cron the scheduler can read, in UTC because there is no time zone
  # database in this release; a webhook names its provider and is otherwise the
  # executor's business, unless it names a GitHub repository, which makes it the App's and
  # its shape the plane's (`GitHub.Issue`).
  defp validate_source(changeset) do
    case get_field(changeset, :source) do
      %{"kind" => "schedule"} = source ->
        changeset
        |> validate_cron(source["cron"])
        |> validate_tz(source["tz"])

      %{"kind" => "webhook", "repository" => _} = source ->
        source
        |> Issue.source_problems()
        |> Enum.reduce(changeset, &add_error(&2, :source, &1))

      %{"kind" => kind} when kind in @source_kinds ->
        changeset

      _other ->
        add_error(changeset, :source, "has a kind of #{Enum.join(@source_kinds, ", ")}")
    end
  end

  # Checked here so an administrator is told while they are still looking at the form,
  # and again at send, where the host is resolved. A name is not an address: a target
  # that was fine when it was saved can answer `127.0.0.1` today.
  defp validate_notify_url(changeset) do
    case Notify.validate(get_field(changeset, :notify_url)) do
      :ok -> changeset
      {:error, reason} -> add_error(changeset, :notify_url, reason)
    end
  end

  defp validate_cron(changeset, cron) do
    case Cron.parse(cron) do
      {:ok, _parsed} -> changeset
      {:error, reason} -> add_error(changeset, :source, "cron is not readable: #{reason}")
    end
  end

  defp validate_tz(changeset, tz) when tz in @utc, do: changeset

  defp validate_tz(changeset, tz) do
    add_error(changeset, :source, "tz #{inspect(tz)} is not supported; this plane keeps UTC")
  end
end
