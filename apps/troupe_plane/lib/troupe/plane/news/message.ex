defmodule Troupe.Plane.News.Message do
  @moduledoc """
  One message an administrator wrote for everybody in the organisation. It shows from
  `show_from` until `retire_at`, or until somebody retires it where none is set.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "news" do
    field(:title, :string)
    field(:body, :string, default: "")
    field(:tone, :string, default: "info")
    field(:show_from, :utc_datetime_usec)
    field(:retire_at, :utc_datetime_usec)
    field(:created_by, :string)
    field(:updated_by, :string)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
