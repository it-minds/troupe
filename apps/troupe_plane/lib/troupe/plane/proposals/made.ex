defmodule Troupe.Plane.Proposals.Made do
  @moduledoc """
  A trigger a person's yes to a proposal made: the team's trigger, the person, the session
  and the proposal it came from, and the artifact it reruns. Gone with the trigger, so a
  trigger deleted no longer counts against the person and no longer reruns the artifact.

  It holds the head of the rerun's chain (`Troupe.Plane.Triggers.Chain`): the session and
  archive seq the next run starts from, and when what they hold was published. On a plane
  whose repository holds the triggers the yes makes none, so the row has no `trigger_id` and
  waits under its `name`; until a commit makes that trigger it counts for nothing.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "trigger_proposals" do
    belongs_to(:trigger, Troupe.Plane.Triggers.Trigger)
    belongs_to(:team, Troupe.Plane.Identity.Team)
    belongs_to(:user, Troupe.Plane.Identity.User)
    field(:session_id, :string)
    field(:proposal, :string)
    field(:artifact_id, :string)
    field(:name, :string)
    field(:head_session_id, :string)
    field(:head_seq, :integer)
    field(:head_published_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
