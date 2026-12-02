defmodule Troupe.Plane.Repo.Migrations.TriggerNotifyOnEnd do
  @moduledoc """
  Whether the people a trigger names are told on their own clients when one of its runs
  ends (#1312).

  Off by default and not null: a trigger from before it told nobody, and a run ending is
  news only to somebody who asked for it.
  """

  use Ecto.Migration

  def change do
    alter table(:triggers) do
      add(:notify_on_end, :boolean, null: false, default: false)
    end
  end
end
