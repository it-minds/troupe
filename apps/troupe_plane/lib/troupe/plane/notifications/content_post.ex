defmodule Troupe.Plane.Notifications.ContentPost do
  @moduledoc """
  One post an agent made to a channel (#1682), written as `sending` before it is sent and
  with its outcome (`posted`, `failed`) after: by it one call posts at most once, and a
  day's posts are counted. `via` is `pod` or `laptop`. Never the text, the title or the URL.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "channel_posts" do
    field(:subject, :string)
    field(:session_id, :string)
    field(:call_id, :string)
    field(:channel, :string)
    field(:bytes, :integer)
    field(:outcome, :string)
    field(:reason, :string)
    field(:via, :string)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
