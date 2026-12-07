defmodule Troupe.Plane.Artifacts.State do
  @moduledoc """
  An artifact's shared state document (`Troupe.Plane.Artifacts.States`): the JSON its page
  saved last, as text, its size, its `version` and who saved it when. One row per artifact,
  gone with the artifact's.
  """

  use Ecto.Schema

  @primary_key {:artifact_id, :string, autogenerate: false}

  schema "artifact_states" do
    field(:document, :string)
    field(:bytes, :integer)
    field(:version, :integer)
    # The subject of the person who saved it last.
    field(:updated_by, :string)
    field(:updated_at, :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
