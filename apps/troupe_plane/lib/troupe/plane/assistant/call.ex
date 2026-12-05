defmodule Troupe.Plane.Assistant.Call do
  @moduledoc """
  One call the plane made to its own model, kept whatever happened.

  `outcome` is how it ended: `answered`, `refused` (the provider said no), `unreachable`
  (no answer, a 5xx, or an address the plane may not reach) or `malformed` (an answer that
  does not hold to the purpose's schema), with `_unformatted` where the provider refused
  `response_format` and was asked once more without it, and `_retried` where a 429 or a
  5xx was tried once more. One row for the ask, never one per attempt.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "assistant_calls" do
    field :purpose, :string
    field :model, :string
    field :input_tokens, :integer, default: 0
    field :output_tokens, :integer, default: 0
    field :cost_micros, :integer, default: 0
    field :priced, :boolean, default: false
    field :request_id, :string
    field :actor, :string
    field :duration_ms, :integer, default: 0
    field :outcome, :string
    field :occurred_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}

  @fields ~w(purpose model input_tokens output_tokens cost_micros priced request_id actor duration_ms outcome occurred_at)a

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(call, attrs) do
    call
    |> cast(attrs, @fields)
    |> validate_required([:purpose, :actor, :outcome, :occurred_at])
  end
end
