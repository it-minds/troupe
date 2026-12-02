defmodule Troupe.Plane.News.Dismissal do
  @moduledoc """
  One person has read one message and put it away. A message with no row for a person is
  one they have still to see.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "news_dismissals" do
    belongs_to(:news, Troupe.Plane.News.Message)
    belongs_to(:user, Troupe.Plane.Identity.User)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
