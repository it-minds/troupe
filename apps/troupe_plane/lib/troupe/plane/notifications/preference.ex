defmodule Troupe.Plane.Notifications.Preference do
  @moduledoc """
  One choice of a person's: whether an event is told on a kind of channel. A pair with no
  row is on.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "notification_preferences" do
    belongs_to(:user, Troupe.Plane.Identity.User)
    field(:event, :string)
    field(:kind, :string)
    field(:enabled, :boolean)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
