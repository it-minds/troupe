defmodule Troupe.Plane.Admin.Console do
  @moduledoc """
  Where in the console each administrative method is done, and which deliberately are not.

  `Troupe.Plane.AdminParityTest` proves the context, the JSON-RPC surface and the MCP tools
  agree. Nothing proved the *console* did — which is exactly how `admin.profile.put` came to
  be in the TypeScript client and reachable from no screen at all. A capability that exists
  in the API and nowhere a person can click is a capability the product does not really have,
  and the way it happens is never a decision: somebody adds a method, the screen is a
  separate job, and the separate job does not happen.

  So it is written down here, beside the method table, and asserted by a test that fails on
  a new method. Adding a method now means answering one question — *where does somebody do
  this* — and `:api_only` is an allowed answer as long as it comes with a reason.

  ## The console is the one at `/console`

  The areas are the console's map (`clients/gui/apps/console/src/nav.ts`): the slot above
  the groups, where a question asked across the whole map sits (Check access) and where the
  console opens (Overview), and its five groups, ordered by the administrator's task. The
  plane serves no page of its own under `/admin` any more: each address there goes to the
  console, so there is nothing else a method could be placed on.

  Two tests hold this to the console. `Troupe.Plane.ConsoleCoverageTest` fails on a method
  with no placement, and on a placement on an area the map does not have. The console's own
  `test/coverage.test.ts` reads this file and fails on a placement the console does not
  keep: a method it neither calls nor owes on that same area in its `owed.ts`, which is the
  console's account of what it has still to draw.

  ## What a reason has to be

  A sentence about why a person would not click it, not a note that the screen is not built
  yet. `admin.index.rebuild` is a recovery operation somebody runs from a shell during an
  incident; that is a reason. "No screen for this yet" is a backlog item wearing a reason's
  clothes, and belongs in the console's `owed.ts` with the area it will be drawn on.
  """

  @typedoc """
  Where an administrator does this: an area of the console's map, by the id the map gives
  it, or nowhere, with the reason.
  """
  @type placement :: {:area, atom()} | {:api_only, String.t()}

  # The console's map, as `nav.ts` has it: above the groups, a question asked across the whole
  # map (which tools can these sessions reach) and where the console opens; then the groups
  # by task: what support looks up (a session, a team, a person), what a session is given,
  # what carries the sessions, what the plane holds and did, and who may do what. A group's
  # name is in no address, so the groups move areas between them without moving a link.
  @top ~w(access overview)a
  @look_up ~w(sessions teams identity)a
  @set_up ~w(profiles bundles integrations triggers)a
  @run ~w(pods hosts budgets connections)a
  @oversee ~w(artifacts memory runs feedback)a
  @govern ~w(signin policy clients organisation news audit)a

  @doc "Every area of the console's map, in the order the map shows them: the top slot's, then the groups'."
  @spec areas() :: [atom()]
  def areas, do: @top ++ Enum.flat_map(groups(), &elem(&1, 1))

  @doc "The areas above the groups, as the map shows them before any group."
  @spec top() :: [atom()]
  def top, do: @top

  @doc "The five groups, as the map heads them."
  @spec groups() :: [{String.t(), [atom()]}]
  def groups do
    [
      {"Look up", @look_up},
      {"Set up", @set_up},
      {"Run", @run},
      {"Oversee", @oversee},
      {"Govern", @govern}
    ]
  end

  # Keyed by the context function rather than the method name, because the context is the
  # thing every surface renders and the method name is one surface's spelling of it. A
  # function a screen reaches as well as its own area's (Teams lists groups to link) is
  # placed once, where an administrator would look for it first.
  @placements %{
    # -- Above the groups ----------------------------------------------------
    # The matrix of many sessions against one server, with the exceptions first.
    access_check: {:area, :access},
    overview: {:area, :overview},
    # Ask the plane, a panel on Overview while its switches are on.
    assistant_usage: {:area, :overview},

    # -- Look up -------------------------------------------------------------
    sessions_list: {:area, :sessions},
    session_erase: {:area, :sessions},
    session_erase_preview: {:area, :sessions},
    sessions_agent_set: {:area, :sessions},
    sessions_agent_move: {:area, :sessions},
    # One session's tools with the layer that decided each: the session sheet, on Sessions.
    session_access: {:area, :sessions},
    teams_list: {:area, :teams},
    team_enable: {:area, :teams},
    team_update: {:area, :teams},
    team_link: {:area, :teams},
    team_unlink: {:area, :teams},
    team_unlink_preview: {:area, :teams},
    team_disable: {:area, :teams},
    team_disable_preview: {:area, :teams},
    team_grant: {:area, :teams},
    team_revoke: {:area, :teams},
    team_admin_add: {:area, :teams},
    team_admin_remove: {:area, :teams},
    groups_list: {:area, :identity},
    identity_duplicates: {:area, :identity},
    identity_adopt: {:area, :identity},
    principals_list: {:area, :identity},
    principal_create: {:area, :identity},
    principal_rotate: {:area, :identity},
    principal_disable: {:area, :identity},

    # -- Set up --------------------------------------------------------------
    profiles_list: {:area, :profiles},
    profile_get: {:area, :profiles},
    profile_put: {:area, :profiles},
    preview: {:area, :profiles},
    profile_delete: {:area, :profiles},
    profile_choices: {:area, :profiles},
    profile_agents: {:area, :profiles},
    # How the profile's pods were used, drawn on its page.
    fleet_history: {:area, :profiles},
    provisioning_mode: {:area, :profiles},
    # Checking one host is a question the profile editor asks while somebody is editing a
    # profile; Integrations answers it for every host at once, which is a different question.
    mcp_check: {:area, :profiles},
    # A test call of one of a profile's tools, on the profile's page beside its servers.
    mcp_call: {:area, :profiles},
    bundles_list: {:area, :bundles},
    bundle_channels: {:area, :bundles},
    bundle_get: {:area, :bundles},
    bundle_validate: {:area, :bundles},
    # The agent builder in the bundle editor asks it as an agent's fields are typed.
    agent_check: {:area, :bundles},
    bundle_preview: {:area, :bundles},
    bundle_publish: {:area, :bundles},
    bundle_retire: {:area, :bundles},
    triggers_list: {:area, :triggers},
    trigger_put: {:area, :triggers},
    trigger_delete: {:area, :triggers},
    trigger_run: {:area, :triggers},
    trigger_fix: {:area, :triggers},
    trigger_revisions: {:area, :triggers},
    trigger_key_rotate: {:area, :triggers},
    triggers_repository: {:area, :triggers},
    trigger_copy: {:area, :triggers},
    integrations: {:area, :integrations},
    notification_channels_list: {:area, :integrations},
    notification_channel_put: {:area, :integrations},
    notification_channel_delete: {:area, :integrations},
    notification_channel_test: {:area, :integrations},
    notification_channel_key_rotate: {:area, :integrations},
    notification_channel_presets: {:area, :integrations},
    github_get: {:area, :integrations},
    github_put: {:area, :integrations},
    github_check: {:area, :integrations},
    github_deliveries: {:area, :integrations},
    github_delete: {:area, :integrations},
    signing_get: {:area, :integrations},
    signing_rotate: {:area, :integrations},
    releases_list: {:area, :integrations},
    releases_mirror: {:area, :integrations},

    # -- Run -----------------------------------------------------------------
    pod_drain: {:area, :pods},
    # Beside the pods rather than in the editor: bootstrapping a repository is every
    # profile at once, and the page that lists every profile's workers is where somebody
    # about to do it is.
    profiles_export: {:area, :pods},
    provisioners: {:area, :hosts},
    hosts_list: {:area, :hosts},
    host_register: {:area, :hosts},
    host_rotate: {:area, :hosts},
    host_set_enabled: {:area, :hosts},
    person_budget: {:area, :budgets},
    budget_explain: {:area, :budgets},
    connections: {:area, :connections},

    # -- Oversee -------------------------------------------------------------
    # Every artifact, and an artifact's page as its administrator reads it.
    artifacts_list: {:area, :artifacts},
    artifact_get: {:area, :artifacts},
    artifact_takedown: {:area, :artifacts},
    # The organisation's, the teams' and the people's documents are on Memory; a profile's
    # is edited on the profile's own page as well, through the same three.
    memory_people: {:area, :memory},
    memory_person: {:area, :memory},
    memory_list: {:area, :memory},
    memory_get: {:area, :memory},
    memory_preview: {:area, :memory},
    memory_put: {:area, :memory},
    memory_rollback: {:area, :memory},
    memory_nudge: {:area, :memory},
    # What agents proposed waits on Memory, counted on the Overview.
    memory_proposals: {:area, :memory},
    memory_accept: {:area, :memory},
    memory_decline: {:area, :memory},
    runs_list: {:area, :runs},
    run_review: {:area, :runs},
    # What people sent from their app, read, raised as an issue by hand and closed.
    feedback_list: {:area, :feedback},
    feedback_get: {:area, :feedback},
    feedback_mark: {:area, :feedback},
    feedback_raised: {:area, :feedback},

    # -- Govern --------------------------------------------------------------
    provider_get: {:area, :signin},
    provider_check: {:area, :signin},
    provider_put: {:area, :signin},
    provider_reset: {:area, :signin},
    scim_get: {:area, :signin},
    scim_rotate: {:area, :signin},
    scim_delete: {:area, :signin},
    scim_update: {:area, :signin},
    settings_list: {:area, :policy},
    setting_put: {:area, :policy},
    setting_reset: {:area, :policy},
    setting_effective: {:area, :policy},
    # Placed on Policy because that is where the value it gates is saved, and a save gated
    # on a check somewhere else is a gate somebody walks around.
    identity_check: {:area, :policy},
    clients_get: {:area, :clients},
    clients_put: {:area, :clients},
    # What the organisation tells everybody: written, scheduled and retired on its own page.
    news_list: {:area, :news},
    news_put: {:area, :news},
    news_retire: {:area, :news},
    audit_list: {:area, :audit},
    audit_verify: {:area, :audit}
  }

  @doc """
  Where each context function is reached from.

  A function missing from this map is the failure the coverage test exists to catch, so it
  is *absent* rather than defaulted: a default would make a new method quietly API-only.
  """
  @spec placements() :: %{atom() => placement()}
  def placements, do: @placements

  @doc "Where one function is reached from, or `nil` if nobody has said."
  @spec placement(atom()) :: placement() | nil
  def placement(function), do: Map.get(@placements, function)

  @doc """
  Everything reachable from no area, with the reason it is not.

  Short on purpose, and each entry should look wrong the moment it stops being true.
  """
  @spec api_only() :: [{atom(), String.t()}]
  def api_only do
    for {function, {:api_only, reason}} <- @placements, do: {function, reason}
  end
end
