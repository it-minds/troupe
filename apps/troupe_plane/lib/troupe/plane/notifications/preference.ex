defmodule Troupe.Plane.Notifications.Preference do
  @moduledoc """
  One choice of a person's: whether an event is told on a channel instance. A pair with no
  row is on. The column is still `kind`, from when the channels were a closed list of
  kinds; it holds the instance's name, and the two kinds there were are the two built-in
  instances, `app` and `push`, so every row kept before means what it meant.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "notification_preferences" do
    belongs_to(:user, Troupe.Plane.Identity.User)
    field(:event, :string)
    field(:instance, :string, source: :kind)
    field(:enabled, :boolean)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
