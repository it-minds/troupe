defmodule Troupe.Plane.Fleet.Worker do
  @moduledoc """
  One pod, as the plane sees it.

  A pod enrols by presenting its projected ServiceAccount token; the namespace in the
  answer decides the profile, so a pod can only enrol as its own. After that it
  heartbeats capacity, active sessions, disk use, its loaded bundle hash and, where its
  cgroup says, its memory and CPU, and the plane stops placing on it the moment it goes
  quiet.

  `namespace` and `pod_name` together are the identity: a pod that comes back after a
  restart is the same pod, with the same ordinal and the same PVC. `pod_uid` tells one
  incarnation of it from the next, which only an upgrade has to, and `upgrade_pending` is
  whether the operator last said this one runs an older revision. `retiring` is whether it
  drains because the scaler is removing it, and only a draining pod is.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "workers" do
    field :profile, :string
    field :ordinal, :integer
    field :pod_name, :string
    field :pod_uid, :string
    field :namespace, :string
    field :endpoint, :string
    field :node_name, :string

    field :enrolled_at, :utc_datetime_usec
    field :last_heartbeat_at, :utc_datetime_usec
    field :healthy, :boolean, default: false
    field :draining, :boolean, default: false
    field :retiring, :boolean, default: false
    field :upgrade_pending, :boolean, default: false
    field :capacity, :integer, default: 0
    field :active_sessions, :integer, default: 0
    field :disk_used_bytes, :integer, default: 0
    field :disk_total_bytes, :integer, default: 0
    field :memory_bytes, :integer
    field :cpu_millicores, :integer
    field :bundle_hash, :string
    field :version, :string

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @fields [
    :profile,
    :ordinal,
    :pod_name,
    :pod_uid,
    :namespace,
    :endpoint,
    :node_name,
    :enrolled_at,
    :last_heartbeat_at,
    :healthy,
    :draining,
    :retiring,
    :upgrade_pending,
    :capacity,
    :active_sessions,
    :disk_used_bytes,
    :disk_total_bytes,
    :memory_bytes,
    :cpu_millicores,
    :bundle_hash,
    :version
  ]

  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(worker, attrs) do
    worker
    |> cast(attrs, @fields)
    |> validate_required([:profile, :ordinal, :pod_name, :namespace])
    |> unique_constraint([:namespace, :pod_name])
    |> retiring_only_while_draining()
  end

  # A pod retires by draining. One that is not draining, because it restarted and enrolled
  # again or was put back into service, is not being removed either.
  defp retiring_only_while_draining(changeset) do
    if get_field(changeset, :draining),
      do: changeset,
      else: put_change(changeset, :retiring, false)
  end

  @doc """
  How full a pod's disk is, as a fraction.

  Placement skips a pod above the high watermark, because a session that cannot write
  its workspace is worse than one that waited for room.
  """
  @spec disk_fraction(t()) :: float()
  def disk_fraction(%__MODULE__{disk_total_bytes: total}) when total <= 0, do: 0.0
  def disk_fraction(%__MODULE__{disk_used_bytes: used, disk_total_bytes: total}), do: used / total
end
