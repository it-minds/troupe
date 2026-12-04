defmodule Troupe.Plane.Views.View do
  @moduledoc """
  One view of a session (`Troupe.Plane.Views`): a page an MCP server's `ui://` resource
  gave a tool call (`kind` `server`), or an artifact published from the session with the
  bridge's manifest (`kind` `artifact`). Bound to its session: the row goes with the
  session's (`on_delete: :delete_all`), and nothing lists it as an artifact.

  A server's view keeps its files here, its document and the scripts taken out of it
  (`files`, each `{path, content_type, text}`), with the origins the resource declared for
  `connect-src`; an artifact's is the artifact's own files, read through the artifact at
  every request, so whoever may no longer read the artifact may no longer open the view.
  """

  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}

  schema "session_views" do
    field(:session_id, :string)
    # `server` or `artifact`.
    field(:kind, :string)
    # The session's MCP server the view calls tools on, as the session names it: the one
    # that served it, or the one an artifact's manifest names; nil for an artifact naming none.
    field(:server, :string)
    # The tool whose call gave it, and that call, for a server's view.
    field(:tool, :string)
    field(:call_id, :string)
    field(:uri, :string)
    field(:title, :string)
    field(:files, {:array, :map}, default: [])
    field(:connect_domains, {:array, :string}, default: [])
    field(:blocked, {:array, :map}, default: [])
    field(:artifact_id, :string)
    field(:artifact_version, :integer)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
