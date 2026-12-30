defmodule Troupe.Plane.Repo.Migrations.ConfigBundleResolvedFrom do
  use Ecto.Migration

  # What a held channel's version was resolved from: the ConfigMaps its skills named.
  def change do
    alter table(:config_bundle_holds) do
      add(:resolved_from, {:array, :map}, null: false, default: [])
    end
  end
end
