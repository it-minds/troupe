defmodule Troupe.Plane.Notifications.Handle do
  @moduledoc """
  What a person put in `{{handle}}` for one webhook channel instance (#1346): how the chat
  tool behind it names them, `<@U0123ABC>` on Slack or a UPN on Teams, so a team's channel
  can mention them without the plane holding an account mapping. Theirs to set and clear.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "notification_handles" do
    belongs_to(:user, Troupe.Plane.Identity.User)
    field(:instance, :string)
    field(:handle, :string)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
