defmodule Troupe.Plane.Notifications.Delivery do
  @moduledoc """
  One notification to one person on one channel instance, and what became of it:
  `pending` while the plane tries, then `delivered`, `undelivered` (with the last error) or
  `gone` (the channel says the person's end of it no longer exists). `key` names the
  occurrence of the event, the same across retries, so it is recorded and told once.
  `payload` is the event's fixed shape, lifecycle only.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @states ~w(pending delivered undelivered gone)

  schema "notification_deliveries" do
    belongs_to(:user, Troupe.Plane.Identity.User)
    field(:key, :string)
    field(:event, :string)
    field(:instance, :string)
    field(:session_id, :string)
    field(:team, :string)
    field(:payload, :map, default: %{})
    field(:state, :string, default: "pending")
    field(:attempts, :integer, default: 0)
    field(:last_error, :string)
    field(:delivered_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "Where a delivery can stand: `pending`, then one of the three terminal states."
  @spec states() :: [String.t()]
  def states, do: @states
end
