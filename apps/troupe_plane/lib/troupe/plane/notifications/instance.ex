defmodule Troupe.Plane.Notifications.Instance do
  @moduledoc """
  One webhook channel instance (#1346): a URL the plane posts a person's notifications to,
  in the shape a preset or a template of its own gives.

  `name` is unique on the plane and is what a person's choice names. `team_id` is the team
  it belongs to, `nil` for the organisation's. `user_id` is the person it is theirs alone
  (#1347), `nil` for an administrator's: a person's own is named `<their name>.<eight hex>`,
  which no administrator's name can be. `default_on` is what a person who chose
  nothing gets on it: off unless the administrator said otherwise. `state` is `ok`, or
  `gone` once the URL answered 404 or 410 to every attempt, which a new URL clears.
  `accepts_content` is the administrator's mark that agents may post their own text there,
  and `accepts_sensitive`, only with the first, that sensitive sessions may too (#1682).
  `key_version` is the version of its signing key in OpenBao transit, which is never in a
  row. `resource_generation` is set where a gitops plane read it from a resource.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "notification_channels" do
    field(:name, :string)
    field(:url, :string)
    field(:preset, :string)
    field(:template, :string)
    belongs_to(:team, Troupe.Plane.Identity.Team)
    belongs_to(:user, Troupe.Plane.Identity.User)
    field(:default_on, :boolean, default: false)
    field(:accepts_content, :boolean, default: false)
    field(:accepts_sensitive, :boolean, default: false)
    field(:state, :string, default: "ok")
    field(:gone_reason, :string)
    field(:gone_at, :utc_datetime_usec)
    field(:key_version, :integer)
    field(:key_rotated_at, :utc_datetime_usec)
    field(:key_rotated_by, :string)
    field(:resource_generation, :integer)
    field(:created_by, :string)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
