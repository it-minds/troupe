defmodule Troupe.Plane.Repo.Migrations.SessionActivationError do
  @moduledoc """
  Why a session's pods could not wake it, kept on its row: `activation_error`, the last
  failure's class and sentence as the pod said them, how many tries in a row failed, when
  the last one did and when the next may be made (`class`, `message`, `attempts`,
  `last_at`, `next_at`). Null for a session that woke, which is every row there is now.

  One nullable column and nothing that was there changes, so a plane rolled back to before
  it runs as it did and retries a session it cannot wake as it used to.
  """

  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add(:activation_error, :map)
    end
  end
end
