defmodule Troupe.Plane.Push.Subscription do
  @moduledoc """
  One browser of a person's that takes Web Push: the push service's endpoint, and the
  browser's public key and authentication secret, base64url as the browser gave them;
  and what the person calls it (#1347), `nil` until they name it.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "push_subscriptions" do
    belongs_to(:user, Troupe.Plane.Identity.User)
    field(:endpoint, :string)
    field(:p256dh, :string)
    field(:auth, :string)
    field(:name, :string)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
