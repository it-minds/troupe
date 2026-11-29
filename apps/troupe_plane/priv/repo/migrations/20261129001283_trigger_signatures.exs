defmodule Troupe.Plane.Repo.Migrations.TriggerSignatures do
  @moduledoc """
  A sender's signature a webhook trigger checks beside its key: the scheme, the header it
  is read from, and the version of the transit key that holds its secret. The secret is
  not here: it is in transit, as an HMAC key that cannot be exported, and a row says only
  that there is one and when and by whom it was last set.
  """

  use Ecto.Migration

  def change do
    alter table(:triggers) do
      add(:signature_scheme, :string)
      add(:signature_header, :string)
      add(:signature_version, :integer)
      add(:signature_rotated_at, :utc_datetime_usec)
      add(:signature_rotated_by, :string)
    end
  end
end
