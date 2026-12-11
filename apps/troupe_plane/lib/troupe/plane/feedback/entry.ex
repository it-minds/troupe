defmodule Troupe.Plane.Feedback.Entry do
  @moduledoc """
  One piece of feedback a person sent: general, or a report of a session they were in,
  with the turn it was sent from. Its words and the facts the client filled in are the
  person's; its state, the issue address and who handled it are the administrators'.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "feedback" do
    belongs_to(:team, Troupe.Plane.Identity.Team)
    belongs_to(:user, Troupe.Plane.Identity.User)
    field(:subject, :string)
    field(:kind, :string)
    field(:session_id, :string)
    field(:seq, :integer)
    field(:text, :string)
    field(:facts, :map, default: %{})
    field(:state, :string, default: "new")
    field(:issue_url, :string)
    field(:handled_by, :string)
    field(:handled_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
