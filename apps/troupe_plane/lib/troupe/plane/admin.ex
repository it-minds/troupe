defmodule Troupe.Plane.Admin do
  @moduledoc """
  Everything an administrator can do, in one place.

  The console, the admin JSON-RPC and the MCP tool list are three renderings of this
  module and nothing else. That is the Forbidden list's "any client, including our own
  console, using anything but public APIs" made structural rather than remembered: a
  console that reached into `Fleet` or `Identity` directly would be a private path into
  the plane, and a console with a button no other client can press would be a feature
  only one kind of operator has. `Troupe.Plane.AdminParityTest` enumerates this module
  and asserts each function has both a method and a tool.

  ## Two roles

  `platform_admin` comes from an identity-provider group named in configuration — not
  assigned in Troupe, because an admin role Troupe could grant would be a way to escalate
  inside Troupe. `team_admin` is assigned per team by a platform admin and is scoped to
  that team.

  ## What neither can do

  Read session content. Every session-shaped answer here is the same metadata
  `sessions.list` returns, and there is no method that returns events — not as a
  restriction applied at the edge, but because the function does not exist. Break-glass
  access is out of scope, so there is nothing to bypass.

  ## Shape

  Every function takes an actor as its first argument and returns `{:ok, result}` or
  `{:error, %Error{}}`. The actor carries the role, so authorisation is decided here and
  once — a surface that decided it for itself would be a surface that could decide it
  differently.
  """

  alias Troupe.Plane.{
    Artifacts,
    Assistant,
    Audit,
    Breakglass,
    Budget,
    Bundles,
    ClientsSeen,
    ClientVersions,
    ClusterPolicy,
    Connections,
    Drain,
    Erasure,
    Feedback,
    Fleet,
    GitHub,
    Gitops,
    Identity,
    Ledger,
    Memory,
    News,
    ProfileBudget,
    Releases,
    Signing
  }

  alias Troupe.Plane.Admin.{MCPCall, NotificationChannels, SessionAccess}
  alias Troupe.Plane.Control.TLS
  alias Troupe.Plane.Fleet.{Bundle, Extends, History, Provisioner, Scaler, SizeClass, Sweeper, Worker}
  alias Troupe.Plane.GitHub.Issue, as: GitHubIssue
  alias Troupe.Plane.GitHub.Issues, as: GitHubIssues
  alias Troupe.Plane.GitHub.Policy, as: GitHubPolicy
  alias Troupe.Plane.Gitops.Bundles, as: GitopsBundles
  alias Troupe.Plane.Gitops.GitHubApp, as: GitopsGitHubApp
  alias Troupe.Plane.Gitops.Profiles, as: GitopsProfiles
  alias Troupe.Plane.Gitops.TriggerCopies
  alias Troupe.Plane.Gitops.Triggers, as: GitopsTriggers
  alias Troupe.Plane.Identity.ServicePrincipal
  alias Troupe.Plane.{
    KMSCheck,
    Names,
    OIDC,
    Principals,
    ProfileView,
    Provision,
    Reach,
    Sessions,
    Settings,
    Triggers
  }
  alias Troupe.Plane.Notifications.Instances
  alias Troupe.Plane.SCIM.Connector
  alias Troupe.Plane.Sessions.{AgentMove, Session}
  alias Troupe.Plane.Settings.Ladder
  alias Troupe.Plane.Triggers.{Notify, Revision, Signature, Trigger}
  alias Troupe.Protocol.{AgentDefinition, AgentRule}
  alias Troupe.Protocol.Bundle, as: Document
  alias Troupe.Protocol.Error
  alias Troupe.Protocol.Memory.Entries
  alias Troupe.Protocol.ProviderTypes
  alias Troupe.Protocol.Words
  alias Troupe.WorkerProfile

  require Logger

  @type actor :: %{
          :subject => String.t(),
          :role => :platform_admin | :team_admin | :none,
          :teams => [String.t()],
          optional(:breakglass) => boolean()
        }
  @type result :: {:ok, term()} | {:error, Error.t()}

  # -- who is asking ----------------------------------------------------------

  @doc """
  Work out what an authenticated user may administer.

  A platform admin is a member of the configured group; a team admin is named on a team.
  Derived on every call rather than carried in a token, so revoking an admin takes effect
  on their next request instead of at their next login.
  """
  @spec actor_for(Identity.User.t()) :: actor()
  def actor_for(%Identity.User{kind: "service"} = user) do
    # A principal can create and steer sessions and nothing else. Not even a team admin
    # of its own team: a credential that could create more of itself would be the
    # escalation the whole arrangement refuses.
    %{subject: user.subject, role: :none, teams: []}
  end

  def actor_for(%Identity.User{kind: "breakglass"} = user) do
    # From the token's claims and nothing in the database: the door was checked when the
    # token was minted, and what it makes you holds until the token expires. `breakglass`
    # rides on the actor so `me` and a page can say so.
    %{"subject" => user.subject} |> Breakglass.actor() |> Map.put(:breakglass, true)
  end

  def actor_for(%Identity.User{} = user) do
    teams = Identity.teams_for(user)
    group = Settings.get("platform_admin_group")

    cond do
      # Against the provider's *groups*, not against enabled teams. A team is something
      # this plane decided to do about a group — it has a budget, grants and a volume —
      # and requiring the admin group to be one would mean a fresh plane could never have
      # an administrator: enabling the first team is itself a platform-admin action.
      group && group in Identity.group_ids_for(user) ->
        %{subject: user.subject, role: :platform_admin, teams: Enum.map(teams, & &1.name)}

      administered = Identity.teams_administered_by(user) ->
        role = if administered == [], do: :none, else: :team_admin
        %{subject: user.subject, role: role, teams: Enum.map(administered, & &1.name)}
    end
  end

  @doc "Whether this actor may administer at all."
  @spec admin?(actor()) :: boolean()
  def admin?(%{role: role}), do: role in [:platform_admin, :team_admin]

  @doc """
  The actor for a subject, or `nil` if that subject administers nothing.

  What a surface calls when all it has is a name rather than a loaded user. The lookup is
  here rather than in each surface so that the API and the CLI cannot disagree about who
  somebody is.
  """
  @spec actor_for_subject(String.t() | nil) :: actor() | nil
  def actor_for_subject(subject) when is_binary(subject) do
    case Identity.get_user(subject) do
      nil -> nil
      user -> user |> actor_for() |> then(&if admin?(&1), do: &1, else: nil)
    end
  end

  def actor_for_subject(_subject), do: nil

  # -- overview ---------------------------------------------------------------

  @doc """
  Fleet health, active sessions and spend per team, scoped to what the actor sees.

  A platform admin's also says what the plane's OpenBao role may do (`openbao`, from
  `KMSCheck`): each grant the plane needs, checked look-only, and for one it lacks the
  sentence and the lines an OpenBao administrator runs to grant it. A team admin's has
  none, since the key manager is the platform's and nothing a team admin can change.
  """
  @spec overview(actor()) :: result()
  def overview(actor) do
    with :ok <- require_admin(actor) do
      teams = visible_teams(actor)

      {:ok,
       %{
         profiles: Enum.map(profiles_for(actor), &profile_summary/1),
         teams: Enum.map(teams, &team_spend/1),
         sessions: %{
           active: count_sessions(actor, "active"),
           dormant: count_sessions(actor, "dormant"),
           read_only: count_sessions(actor, "read_only")
         }
       }
       |> then(&if(actor.role == :platform_admin, do: platform_overview(&1), else: &1))}
    end
  end

  # The key manager and the plane's own model are the platform's: a team admin can change
  # neither, and the model's spend is on the deployment's key, nobody's budget.
  defp platform_overview(overview) do
    overview
    |> Map.put(:openbao, KMSCheck.run())
    |> Map.put(:assistant, Map.put(Assistant.month(), :asks, Assistant.asks()))
  end

  # -- the plane's own model --------------------------------------------------

  @doc """
  A short written reading of a month's spend, by the plane's own model (`usage_analysis`):
  where it went, what is unpriced, and what will bind first. For every team, or one.

  A platform admin's: the model is handed the ledger's figures by model, profile and team
  and the ceilings of the platform, the teams and the profiles, never a person, a session
  or anything a session said, and it spends on the deployment's key. An answer is kept ten
  minutes per team and period and served again, with the `asked_at` of the call that made
  it.
  """
  @spec assistant_usage(actor(), String.t() | nil, String.t() | nil) :: result()
  def assistant_usage(actor, team, period) do
    with :ok <- require_platform_admin(actor),
         {:ok, period} <- assistant_period(period),
         {:ok, found} <- assistant_team(team) do
      case Assistant.ask(Assistant.UsageAnalysis, %{team: found, period: period},
             actor: actor.subject,
             cache: {found && found.name, period}
           ) do
        {:ok, %{"analysis" => analysis}, usage} ->
          {:ok,
           %{
             analysis: analysis,
             model: usage.model,
             cost_micros: usage.cost_micros,
             priced: usage.priced,
             asked_at: usage.asked_at
           }}

        {:error, %Error{} = error} ->
          {:error, error}

        {:error, class} ->
          {:error, Assistant.error(class)}
      end
    end
  end

  defp assistant_period(period) when period in [nil, "", "this_month"], do: {:ok, :this_month}
  defp assistant_period("last_month"), do: {:ok, :last_month}

  defp assistant_period(_other),
    do:
      {:error,
       Error.new(:invalid_params, %{field: "period", reason: "is this_month or last_month"})}

  defp assistant_team(name) when name in [nil, ""], do: {:ok, nil}

  defp assistant_team(name) do
    case Identity.get_team(name) do
      nil -> {:error, Error.new(:not_found, %{team: name})}
      team -> {:ok, team}
    end
  end

  # -- profiles ---------------------------------------------------------------

  @doc """
  What can make a worker, and which guarantee each one does not give.

  Asked of the provisioners rather than of any profile: what a substrate guarantees is a
  property of the substrate, and a row that claimed to be enforced would be a claim the
  cluster never made. A *profile's* own answer is in `profiles_list/1`, because a
  provisioner may give less for one profile than for another. Kubernetes does: egress by
  hostname is the operator's to report per profile, so in general it is the weaker
  guarantee, named in `instead` against the one it stands in for.

  Here rather than read out of `Fleet` by a screen, for the reason every other answer is
  here: the console is an admin API client and gets no private path into the plane.
  """
  @spec provisioners(actor()) :: result()
  def provisioners(actor) do
    with :ok <- require_admin(actor) do
      {:ok,
       Enum.map(Provisioner.implementations(), fn module ->
         # A bare profile of this provisioner, which is what "in general" can mean: the
         # question is what the substrate offers before anybody configures anything. It
         # has no name, so nothing mistakes it for a profile somebody called `kubernetes`.
         account = Provisioner.account(%Fleet.Profile{name: nil, provisioner: module.name()})

         %{
           name: module.name(),
           guarantees: Enum.map(account.given, &to_string/1),
           missing: Enum.map(account.missing, &to_string/1),
           instead: guarantees_instead(account)
         }
       end)}
    end
  end

  @doc """
  Every profile, with its pods, conditions and load.

  In GitOps mode each says where it comes from and what the last pass made of it
  (`gitops`), and a resource the plane refused and has no row for is listed too, so that
  a manifest that never became a profile is somewhere a person will see it. Those are a
  platform admin's: a team admin sees the profiles their teams are granted, and a refused
  resource is granted to nobody.

  Each says its `source`: `row`, or `resource` for one the plane has no row for. A
  `WorkerProfile` applied to the cluster directly is listed as its resource says it, as
  `profile_get/3` composes it, since its pods run and its sessions obey it all the same;
  what only a row keeps (the channel, the room, the budget) is `nil` in it. A team admin
  sees one their teams are granted.
  """
  @spec profiles_list(actor()) :: result()
  def profiles_list(actor) do
    with :ok <- require_admin(actor) do
      reports = gitops_reports()
      profiles = profiles_for(actor)
      refused = refused_only(actor, profiles, reports)

      {:ok,
       Enum.map(profiles, &(&1 |> profile_summary() |> Map.put(:gitops, gitops_state(&1, reports)))) ++
         refused ++ resource_only(actor, profiles, refused, reports)}
    end
  end

  # What a pass reported, by name, in GitOps mode, and nothing in direct mode: a report
  # left from when this plane read a repository says nothing about what it runs now.
  defp gitops_reports do
    if Gitops.enabled?(),
      do: Map.new(Gitops.reports("WorkerProfile"), &{&1.name, &1}),
      else: nil
  end

  defp gitops_state(_profile, nil), do: nil

  defp gitops_state(profile, reports) do
    report = Map.get(reports, profile.name)

    %{
      locked: true,
      source: Gitops.source(),
      # The version of the resource the row was read from; `nil` for a row that never was.
      generation: profile.resource_generation,
      problem: report && report.problem,
      problem_generation: report && report.generation,
      reasons: (report && report.reasons) || []
    }
  end

  # A refused resource with no row has nothing behind it but its name: no pods, no count,
  # no capacity. Listed with those as nothing rather than left out.
  defp refused_only(%{role: :platform_admin}, profiles, reports) when is_map(reports) do
    known = MapSet.new(profiles, & &1.name)

    for {name, %{problem: "refused"}} <- reports, not MapSet.member?(known, name) do
      %Fleet.Profile{name: name, replicas: 0, sessions_per_pod: 0}
      |> profile_summary()
      |> Map.merge(%{source: "resource", gitops: gitops_state(%Fleet.Profile{name: name}, reports)})
    end
  end

  defp refused_only(_actor, _profiles, _reports), do: []

  # Every `WorkerProfile` the cluster holds that the plane has no row for and has not
  # already listed as refused, read as a session on it reads it. A cluster that does not
  # answer, or no cluster, lists none: the rows are still the plane's to answer with.
  defp resource_only(actor, profiles, refused, reports) do
    listed = MapSet.new(profiles ++ refused, & &1.name)
    may_see = resource_names_for(actor)

    case Gitops.list(GitopsProfiles) do
      {:ok, items} ->
        for item <- items,
            name = get_in(item, ["metadata", "name"]),
            is_binary(name),
            not MapSet.member?(listed, name),
            may_see.(name),
            {:ok, %Fleet.Profile{} = profile} <- [Provision.unrecorded(name)] do
          profile
          |> resource_summary()
          |> Map.put(:gitops, gitops_state(profile, reports))
        end

      {:error, _reason} ->
        []
    end
  end

  defp resource_names_for(%{role: :platform_admin}), do: fn _name -> true end

  defp resource_names_for(actor) do
    granted = granted_profiles(actor)
    &MapSet.member?(granted, &1)
  end

  # A profile read from its resource, summarised as a row is, with what only a row keeps
  # (its class, its count, its ceiling, its channel, its budget) as `nil` rather than the
  # defaults an empty row would claim.
  defp resource_summary(profile) do
    profile
    |> profile_summary()
    |> Map.merge(%{
      source: "resource",
      size_class: nil,
      size_class_summary: nil,
      max_sessions: nil,
      budget_micros: nil,
      warm_workers: nil,
      replicas: nil,
      sessions_per_pod: nil,
      capacity_sessions: nil,
      at_once: nil,
      channel: nil,
      bundle_channel: nil
    })
  end

  @doc """
  One profile in full: what was asked for, what policy makes of it, and what is running.

  The three are separate on purpose. A profile whose spec is fine, whose policy verdict is
  a violation, and whose pods are still running the previous image is three different
  problems, and a view that merged them would make each one look like the others.
  """
  #
  # A profile that extends another is read as it was written: `spec` and `written` are
  # what its administrator set, which is what an editor loads and sends back, so that a
  # save keeps following the parent rather than copying it. The summary is the profile in
  # effect, since that is what its pods run. With `effective`, the resolved profile too,
  # each field with the profile it came from.
  #
  # A profile the plane has no row for, applied to the cluster directly, is composed from
  # its `WorkerProfile` as `ProfileView.get/3` composes it, with the same `source` and
  # `not_kept`; where the cluster will not answer it is `profile_rules_unavailable`, as
  # there.
  @spec profile_get(actor(), String.t(), boolean() | nil) :: result()
  def profile_get(actor, name, effective \\ false) do
    with :ok <- require_platform_admin(actor),
         {:ok, source, profile} <- profile_or_resource(name) do
      {:ok,
       source
       |> profile_detail(profile)
       |> then(
         &if(effective == true,
           do: Map.put(&1, :effective, effective_view(source, profile)),
           else: &1
         )
       )}
    end
  end

  defp profile_or_resource(name) do
    case Fleet.get_profile(name) do
      %Fleet.Profile{} = profile ->
        {:ok, "row", profile}

      nil ->
        case Provision.unrecorded(name) do
          {:ok, %Fleet.Profile{} = profile} -> {:ok, "resource", profile}
          {:ok, nil} -> {:error, Error.new(:not_found, %{profile: name})}
          {:error, reason} -> {:error, ProfileView.rules_unavailable(name, reason)}
        end
    end
  end

  # Of a resource the plane holds only the spec and the parent: no class, image or channel
  # of a row's, so neither a verdict the plane would make of what it writes nor a bundle
  # or a budget. The identities are checked against the servers its spec says.
  defp profile_detail("resource", profile) do
    %{
      source: "resource",
      not_kept: ProfileView.not_kept("resource"),
      profile: resource_summary(profile),
      spec: profile.spec,
      written: %{"extends" => profile.extends, "spec" => profile.spec},
      extended_by: Extends.children(profile.name),
      policy: nil,
      bundle: nil,
      budget: nil,
      identity_problems:
        WorkerProfile.identity_problems(WorkerProfile.from_resource(%{"spec" => profile.spec || %{}})),
      gitops: gitops_state(profile, gitops_reports())
    }
  end

  defp profile_detail("row", profile) do
    written = Extends.written(profile)

    %{
      source: "row",
      not_kept: ProfileView.not_kept("row"),
      profile: profile_summary(profile),
      spec: written["spec"],
      written: Map.put(written, "extends", profile.extends),
      extended_by: Extends.children(profile.name),
      policy: Provision.verdict(profile),
      bundle: bundle_state(profile),
      budget: budget_state(profile),
      # A server the bundle calls as the profile's own identity that the profile gives
      # none, or an incomplete one: reported, like a missing Secret, since the bundle and
      # the profile are written by different people and either may come first.
      identity_problems: Provision.identity_problems(profile),
      gitops: gitops_state(profile, gitops_reports())
    }
  end

  # The profile in effect and where each of its fields came from. A profile that extends
  # nothing has all of its own; a chain that no longer resolves says why. One read from its
  # resource stands in for its own row and is walked through the rows above it, and has no
  # bundle: the channel is a row's.
  defp effective_view("resource", profile) do
    own = %{profile.name => %{extends: profile.extends, written: %{"spec" => profile.spec}}}

    case Extends.resolve(profile.name, own) do
      {:ok, resolved} -> %{resolved_view(profile, resolved) | bundle: nil}
      {:error, reason} -> unresolved_view(profile, reason)
    end
  end

  defp effective_view("row", profile) do
    case Extends.resolve(profile.name) do
      {:ok, resolved} -> resolved_view(profile, resolved)
      {:error, reason} -> unresolved_view(profile, reason)
    end
  end

  defp resolved_view(profile, resolved) do
    %{
      extends: profile.extends,
      chain: resolved.chain,
      profile: Extends.row_attrs(resolved),
      fields: Extends.fields(resolved),
      problems: resolved.problems,
      bundle: bundle_view(resolved.bundle)
    }
  end

  defp unresolved_view(profile, reason) do
    %{
      extends: profile.extends,
      chain: [],
      profile: nil,
      fields: [],
      problems: [reason],
      bundle: nil
    }
  end

  # The bundle the profile's pods load: the channel it is on, its hash, the channels of the
  # chain it is made from, and each agent, skill and server with the profile whose channel
  # gave it. `composed` where the plane makes it from more than one channel.
  defp bundle_view(bundle) do
    %{
      channel: bundle.channel,
      hash: bundle.hash,
      composed: Bundles.Effective.composed?(bundle.layers),
      # A channel, or a profile's own servers, by name.
      layers:
        Enum.map(bundle.layers, fn
          %{channel: channel, profile: profile} = layer ->
            Map.merge(%{profile: profile, channel: channel}, Map.take(layer, [:organisation]))

          %{servers: servers, profile: profile} ->
            %{profile: profile, servers: Enum.map(servers, & &1["name"])}
        end),
      entries: bundle.entries,
      problems: bundle.problems
    }
  end

  @doc """
  Create or update a profile, returning the diff that was applied.

  Refused in GitOps mode as `managed_by_gitops` (Decision 736): the profile is a resource a
  repository holds, and a change to it is a commit there. The attempt is in the audit
  trail, as a refused break-glass login is, because somebody trying to change what a
  repository holds is worth being able to find.
  """
  @spec profile_put(actor(), map()) :: result()
  def profile_put(actor, attrs) do
    with :ok <- require_platform_admin(actor),
         {:ok, name} <- require_name(attrs),
         :ok <- not_held_by_repository(actor, "profile.put", name),
         {:ok, attrs} <- without_derived(attrs),
         {:ok, attrs} <- in_effect(attrs),
         :ok <- release_named(attrs),
         :ok <- Provision.check(attrs),
         :ok <- Reach.check(attrs),
         {:ok, below} <- below_in_effect(name, attrs) do
      before = Fleet.get_profile(name)

      case Fleet.put_profile(attrs) do
        {:ok, profile} ->
          changes = Audit.diff(comparable(before), comparable(profile))
          # Its bundle in effect, where the plane composes one for it; each profile below
          # it has its own composed again as it is written.
          Bundles.publish_effective(profile)
          children = rewrite_below(below, actor)

          {:ok, _} =
            Audit.record(actor.subject, "profile.put", name, with_below(changes, children))

          {:ok,
           %{
             profile: profile_summary(profile),
             changes: changes,
             provisioning: provision(profile, actor),
             identity_problems: Provision.identity_problems(profile),
             extended_by: children
           }}

        {:error, changeset} ->
          {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
      end
    end
  end

  # One audit record for the profile that was changed, naming every profile below it that
  # changed with it: one change made, however many resources it rewrote.
  defp with_below(changes, children) when children == %{}, do: changes

  defp with_below(changes, children) do
    below = Map.new(children, fn {child, done} -> {child, done.changes} end)
    Map.put(changes, "extended_by", below)
  end

  # What `profile_put/2` reads of a profile: an administrator's answers and the rest of
  # the resource's spec. `admin.profile.put`'s schema declares exactly these, and a test
  # holds the two together.
  @profile_keys ~w(name image size_class max_sessions budget_micros warm_workers provisioner spec extends)

  # A put that names a parent is resolved before anything checks it: the policy, the
  # reach check and the row's own validation judge the profile in effect, which is what
  # the resource will be, and the row keeps what was written as `own`. Anything this put
  # does not send stays as the profile last wrote it, as the row's columns do for a profile
  # that extends nothing. A put that names none extends nothing, and is the put it always
  # was; a profile that stops extending one keeps what it had in effect, the put laid over
  # it, so that the change is to what it follows and not to what its pods run.
  defp in_effect(attrs) do
    name = attrs["name"]
    row = Fleet.get_profile(name)
    attrs = attrs |> own_servers_only(row) |> under_organisation(row)

    kept = if row && row.extends, do: row.own || %{}, else: %{}
    own = Map.merge(kept, Map.take(attrs, Extends.written_keys()))

    case {presence(attrs["extends"]), row} do
      {nil, %{extends: parent}} when is_binary(parent) ->
        with {:ok, resolved} <- resolve_put(name, %{name => %{extends: parent, written: own}}) do
          {:ok, on_its_own(name, Extends.row_attrs(resolved), own)}
        end

      {nil, _row} when is_map_key(attrs, "spec") ->
        with {:ok, resolved} <-
               resolve_put(name, %{name => %{extends: nil, written: written_of(name, attrs)}}) do
          {:ok, servers_in_effect(attrs, resolved)}
        end

      {nil, _row} ->
        {:ok, Map.merge(attrs, %{"extends" => nil, "own" => nil})}

      {parent, _row} ->
        with :ok <- extends_check(name, parent),
             {:ok, resolved} <- resolve_put(name, %{name => %{extends: parent, written: own}}),
             :ok <- budget_lowers(name, own, resolved) do
          {:ok,
           resolved
           |> Extends.row_attrs()
           |> Map.merge(%{"name" => name, "extends" => parent, "own" => own})}
        end
    end
  end

  # A new profile that says no more than its name still has what lies under every one.
  defp under_organisation(attrs, nil) do
    if Settings.organisation_channel(), do: Map.put_new(attrs, "spec", %{}), else: attrs
  end

  defp under_organisation(attrs, _row), do: attrs

  # A profile that stops extending has one channel of its own, and follows it, unless
  # something is composed with it.
  defp on_its_own(name, attrs, own) do
    named = presence(attrs["spec"]["configBundleChannel"]) || "stable"
    servers = servers_of(own["spec"])
    layers = Bundles.Effective.layers([{name, named, servers}], Settings.organisation_channel())

    Map.merge(attrs, %{
      "name" => name,
      "extends" => nil,
      "own" => nil,
      "config_bundle_channel" => Bundles.Effective.channel_in_effect(name, layers),
      "own_servers" => servers
    })
  end

  # A profile's MCP servers are its own and its bundle's, composed (`Bundles.Effective`), so
  # what a put sends is its own: the servers it wrote, without any that came from a bundle.
  # A caller that read the resource and sends its servers back sends the bundle's too, and
  # those are dropped here as the bundle's, whose next publish would otherwise find them
  # copied into the profile. A put that names no parent has its servers in effect as the
  # chain of one resolves them, with the channel its pods load.
  defp own_servers_only(
         %{"spec" => %{"mcpServers" => sent} = spec} = attrs,
         %Fleet.Profile{} = row
       )
       when is_list(sent) do
    mine =
      if row.extends,
        do: servers_of(row.own["spec"]),
        else: Extends.own_servers(row)

    names = MapSet.new(mine, & &1["name"])
    bundles = for s <- servers_of(row.spec), not MapSet.member?(names, s["name"]), do: s
    own = Enum.reject(sent, &(Map.delete(&1, "override") in bundles))
    Map.put(attrs, "spec", Map.put(spec, "mcpServers", own))
  end

  defp own_servers_only(attrs, _row), do: attrs

  defp servers_of(%{"mcpServers" => servers}) when is_list(servers), do: servers
  defp servers_of(_spec), do: []

  defp servers_in_effect(attrs, %{attrs: resolved, bundle: bundle}) do
    servers = resolved["spec"]["mcpServers"]
    spec = Map.delete(attrs["spec"], "mcpServers")

    Map.merge(attrs, %{
      "spec" => if(servers, do: Map.put(spec, "mcpServers", servers), else: spec),
      "config_bundle_channel" => bundle.channel,
      "own_servers" => servers_of(attrs["spec"]),
      "extends" => nil,
      "own" => nil
    })
  end

  # A profile's budget may only be lowered by one that extends it (`Extends.budget_problem/3`).
  defp budget_lowers(name, own, resolved) do
    case Extends.budget_problem(name, own, resolved) do
      nil ->
        :ok

      reason ->
        {:error, Error.new(:invalid_params, %{budget_micros: own["budget_micros"], reason: reason})}
    end
  end

  defp extends_check(name, parent) do
    case Extends.check(name, parent) do
      :ok -> :ok
      {:error, reason} -> {:error, Error.new(:invalid_params, %{extends: parent, reason: reason})}
    end
  end

  defp resolve_put(name, overrides) do
    case Extends.resolve(name, overrides) do
      {:ok, resolved} -> {:ok, resolved}
      {:error, reason} -> {:error, Error.new(:invalid_params, %{reason: reason})}
    end
  end

  # Every profile below this one, as it would be with this write made, each checked as a
  # put of it would be: a change to a parent that would leave a child the row or the
  # policy refuses is refused, naming the child, before anything is written.
  defp below_in_effect(name, attrs) do
    below = effects_below(name, attrs)

    case Enum.find(below, &match?(%{problem: problem} when is_binary(problem), &1)) do
      nil ->
        {:ok, Enum.map(below, & &1.name)}

      %{name: child, problem: problem} ->
        {:error,
         Error.new(:invalid_params, %{
           extended_by: child,
           reason:
             "#{child} extends #{name}, and with this change it would not be saved: #{problem}"
         })}
    end
  end

  # What each profile below `name` becomes with `attrs` written, the order they extend in:
  # its attributes in effect, the diff from what it is now, and the policy's verdict, or
  # the reason it could not be.
  defp effects_below(name, attrs) do
    overrides = %{name => %{extends: attrs["extends"], written: written_of(name, attrs)}}

    for child <- Extends.descendants(name) do
      with {:ok, resolved} <- Extends.resolve(child, overrides),
           child_attrs = resolved |> Extends.row_attrs() |> Map.put("name", child),
           %{valid?: true} <- Fleet.Profile.changeset(Fleet.get_profile(child), child_attrs) do
        current = Fleet.get_profile(child)
        policy = Provision.verdict(child_attrs)

        %{
          name: child,
          changes: Audit.diff(comparable(current), as_written(current, child_attrs)),
          policy: policy,
          problem: if(policy.allowed?, do: nil, else: Enum.join(policy.violations, "; "))
        }
      else
        {:error, reason} ->
          %{name: child, changes: %{}, policy: nil, problem: reason}

        %Ecto.Changeset{errors: errors} ->
          %{name: child, changes: %{}, policy: nil, problem: changeset_sentence(errors)}
      end
    end
  end

  # What a write leaves a profile having written: for one that extends another, `own` as
  # the write makes it, and otherwise the row's columns with the write's fields over them,
  # which is what a put casts. A profile that stops extending keeps what was in effect.
  defp written_of(name, attrs) do
    case attrs["own"] do
      %{} = own ->
        own

      nil ->
        base =
          case Fleet.get_profile(name) do
            nil -> %{}
            row -> Extends.written(%{row | extends: nil})
          end

        base
        |> Map.merge(Map.take(attrs, Extends.written_keys()))
        |> with_own_servers(attrs["own_servers"])
    end
  end

  # A write that resolved its servers in effect still wrote only its own.
  defp with_own_servers(%{"spec" => %{} = spec} = written, own) when is_list(own) do
    spec = Map.delete(spec, "mcpServers")
    Map.put(written, "spec", if(own == [], do: spec, else: Map.put(spec, "mcpServers", own)))
  end

  defp with_own_servers(written, _own), do: written

  defp changeset_sentence(errors) do
    Enum.map_join(errors, "; ", fn {field, {message, _details}} -> "#{field} #{message}" end)
  end

  # The profiles below one that changed, written again as they now resolve and put into
  # the cluster, each after the one it extends. Their pods roll as for any change to their
  # resource. Answered by name with what changed and how it reached the cluster.
  defp rewrite_below(below, actor) do
    for child <- below, into: %{} do
      current = Fleet.get_profile(child)

      result =
        case Extends.rewrite(child) do
          {:ok, profile} ->
            %{
              changes: Audit.diff(comparable(current), comparable(profile)),
              provisioning: provision(profile, actor)
            }

          {:error, reason} ->
            %{changes: %{}, provisioning: %{state: :not_applied, reason: inspect(reason)}}
        end

      {child, result}
    end
  end

  @doc "The fields of a profile `admin.profile.put` takes, as its schema declares them."
  @spec profile_keys() :: [String.t()]
  def profile_keys, do: @profile_keys

  # Seven fields left the admin surface and the plane writes them now: `replicas` from
  # what is running, and the rest from the size class. A caller that sends one is refused
  # rather than having it dropped — silently ignoring a field somebody typed is how a
  # person comes to believe a number is in force when it is not, and this is exactly the
  # category of mistake the seven fields were causing in the first place.
  @derived ~w(replicas sessionsPerPod sessions_per_pod resources storage)

  defp without_derived(attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
    spec = Map.get(attrs, "spec") || %{}
    sent = Enum.filter(@derived, &(Map.has_key?(attrs, &1) or derived_in?(spec, &1)))

    cond do
      sent != [] ->
        {:error,
         Error.new(:invalid_params, %{
           reason:
             "the plane writes these; set size_class, max_sessions and warm_workers instead",
           not_yours: sent
         })}

      # The row's column, set here, would be a channel the pods are never told about:
      # the operator hands them `spec.configBundleChannel`.
      Map.has_key?(attrs, "config_bundle_channel") ->
        {:error,
         Error.new(:invalid_params, %{
           reason:
             "a profile's bundle channel is spec.configBundleChannel, which its pods follow",
           not_yours: ["config_bundle_channel"]
         })}

      Bundles.Effective.reserved?(spec["configBundleChannel"]) ->
        {:error,
         Error.new(:invalid_params, %{
           reason:
             "#{spec["configBundleChannel"]} is the bundle the plane composes for a profile; " <>
               "name a channel bundles are published to, or extend that profile",
           not_yours: ["spec.configBundleChannel"]
         })}

      true ->
        {:ok, attrs |> Map.take(@profile_keys) |> with_channel() |> no_budget_as_nil()}
    end
  end

  # A budget of zero is no ceiling, as a person's and a team's is, and is kept as none: a
  # zero in the column would be the lower of two ceilings to a profile that extends this one.
  defp no_budget_as_nil(%{"budget_micros" => budget} = attrs)
       when is_integer(budget) and budget <= 0,
       do: Map.put(attrs, "budget_micros", nil)

  defp no_budget_as_nil(attrs), do: attrs

  # The channel has one home, `spec.configBundleChannel`, which the operator gives the
  # pods, and the row's column, which bundles, adoption and a profile's servers follow, is
  # written from it: set in the editor, it reached the pods and never the row. A spec that
  # names none follows `stable`, the resource's default; a put with no spec leaves both.
  defp with_channel(%{"spec" => %{} = spec} = attrs) do
    Map.put(attrs, "config_bundle_channel", presence(spec["configBundleChannel"]) || "stable")
  end

  defp with_channel(attrs), do: attrs

  # `release` stands for the worker image this plane's release names, and a plane deployed
  # without one has nothing for it to stand for. Refused rather than saved: saved, it would
  # reach the cluster with no image at all — the one field the resource cannot be without
  # — and whoever typed it would find out from a pod that never appeared.
  defp release_named(attrs) do
    if Provision.follows_release?(attrs) and is_nil(Provision.release_image()) do
      {:error,
       Error.new(:invalid_params, %{
         image: "release",
         reason:
           "this plane was deployed without a worker image (worker.image in the chart, " <>
             "TROUPE_WORKER_IMAGE), so there is no release to follow; name an image instead"
       })}
    else
      :ok
    end
  end

  # A spec's `storage` holds two answers, as `Provision` writes it: its size is the size
  # class's, and which storage class the disk comes from is a fact about the cluster, which
  # the profile editor asks for. So it is the plane's only where it holds more than
  # `storageClassName`; refusing all of it left the editor unable to save a storage class.
  defp derived_in?(spec, "storage") do
    case Map.get(spec, "storage") do
      nil -> false
      %{} = storage -> Map.keys(storage) -- ["storageClassName"] != []
      _other -> true
    end
  end

  defp derived_in?(spec, key), do: Map.has_key?(spec, key)

  @doc """
  The size classes a profile may be, in the order a console offers them.

  Here rather than read from `Fleet.SizeClass` by whoever is rendering: the console is an
  admin API client and gets no private access, and a model asking over MCP should be able
  to find out what the two words mean without being told them out of band.
  """
  @spec size_classes() :: [String.t()]
  def size_classes, do: SizeClass.names()

  @doc """
  How a profile's pods were used from `from` to `to` (ISO 8601; the last day when both are
  absent), from the plane's per-minute record (`Fleet.History`): the minutes, gathered into
  steps of `step_minutes` so an answer has at most 1,440; what the period comes to (peak and
  typical sessions, minutes at the ceiling, pod-hours, session-hours, how full the pods were,
  starts, waits and refusals, scale-ups and scale-downs); and a pod's memory and CPU by the
  sessions on it. A platform admin reads any profile, a team admin those their teams are
  granted; another is not found, as `admin.profiles.list` leaves it out.
  """
  @spec fleet_history(actor(), String.t() | nil, String.t() | nil, String.t() | nil) :: result()
  def fleet_history(actor, name, from, to) do
    with :ok <- require_admin(actor),
         {:ok, profile} <- readable_profile(actor, name),
         {:ok, from, to} <- period(from, to) do
      {:ok, History.read(profile.name, from, to)}
    end
  end

  defp readable_profile(actor, name) when is_binary(name) do
    case Enum.find(profiles_for(actor), &(&1.name == name)) do
      nil -> {:error, Error.new(:not_found, %{profile: name})}
      profile -> {:ok, profile}
    end
  end

  defp readable_profile(_actor, _name),
    do: {:error, Error.new(:invalid_params, %{reason: "profile names the profile to read"})}

  # Both or neither; to after from. Neither is the day up to now.
  defp period(nil, nil) do
    to = DateTime.utc_now()
    {:ok, DateTime.add(to, -86_400, :second), to}
  end

  defp period(from, to) do
    with {:ok, from} <- instant(from, "from"),
         {:ok, to} <- instant(to, "to") do
      if DateTime.compare(from, to) == :lt,
        do: {:ok, from, to},
        else: {:error, Error.new(:invalid_params, %{reason: "from must be before to"})}
    end
  end

  defp instant(text, name) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> {:ok, at}
      {:error, _} -> {:error, Error.new(:invalid_params, %{reason: "#{name} is not an ISO 8601 time"})}
    end
  end

  defp instant(_absent, name),
    do: {:error, Error.new(:invalid_params, %{reason: "#{name} is needed when the other is given"})}

  @doc """
  What a profile's fields may be, from the lists the plane checks against: each provider
  type `llm.provider` may name, with what it asks for (the protocol's one list, as every
  other place a person picks a provider reads it), and each size class with what it is for.

  So a console offers the choices rather than a text field, and offers none the plane
  would refuse.
  """
  #
  # And `models`, for an agent's model picked rather than typed: what the plane knows a
  # provider serves, each with why. The plane never asks a provider for its list (its key is
  # the pods'), so these are the models it has been told of or seen run: the profile's own,
  # the ones the organisation gives people's machines, the ones sessions have been charged
  # for (the profile's, with one) and the ones its bundle's agents name.
  @spec profile_choices(actor(), String.t() | map() | nil) :: result()
  def profile_choices(actor, profile \\ nil) do
    with :ok <- require_admin(actor),
         {:ok, models} <- known_models(profile) do
      {:ok,
       %{
         provider_types: ProviderTypes.wire(),
         size_classes: size_class_summaries(),
         models: models
       }}
    end
  end

  @machines_model "a model the organisation gives people's machines"

  # Not a name (the API hands a method with no `profile` its params), not a profile.
  defp known_models(profile) when not is_binary(profile) or profile == "" do
    {:ok,
     models_with_why([
       {organisation_models(), @machines_model},
       {Ledger.models_run(nil), "a model this plane's sessions have run on"}
     ])}
  end

  defp known_models(name) do
    with {:ok, _profile} <- fetch_profile(name) do
      {own, bundle} =
        case Extends.resolve(name) do
          {:ok, resolved} ->
            own = get_in(resolved.attrs, ["spec", "llm", "model"])
            {List.wrap(own), resolved.bundle.layers |> compose_layers() |> effective_agents() |> Enum.map(& &1.model)}

          {:error, _reason} ->
            {[], []}
        end

      {:ok,
       models_with_why([
         {own, "the profile's model"},
         {organisation_models(), @machines_model},
         {Ledger.models_run(name), "a model this profile's sessions have run on"},
         {bundle, "a model an agent of its bundle names"}
       ])}
    end
  end

  defp organisation_models do
    for key <- ~w(client_model_default client_model_cheap client_model_expensive),
        value = Settings.get(key),
        is_binary(value),
        String.trim(value) != "",
        do: String.trim(value)
  end

  # Each name once, with the first reason it was found for, sorted by name.
  defp models_with_why(sources) do
    sources
    |> Enum.flat_map(fn {names, why} ->
      for name <- names, is_binary(name), name != "", do: {name, why}
    end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.sort()
    |> Enum.map(fn {name, why} -> %{name: name, why: why} end)
  end

  @doc """
  A profile's agents as its bundle in effect has them, composed through what it extends,
  for the console's builder: each with the fields the builder edits, where it came from,
  its definition, and which of the teams granted the profile may run it. A built-in
  primary the profile offers because its bundle has none of that name is a row too, to
  copy rather than edit; and every agent Troupe ships is beside them, to start one from.

  `delegate` is the subagents an agent can hand work to: its bundle's, when it holds the
  `delegate` tool, which is how the harness decides; `nil` when it cannot delegate. `may`
  is the team's grant resolved as a session of the team's would be, so a grant that allows
  other agents, or denies this one, says false. `loads` is the bundle's skills the agent
  may load, by its own `skills:` or the skill's `agents`, before any grant narrows them:
  an agent that loads none has no `skill` tool on the profile's pods.

  A platform admin's, as editing a bundle is.
  """
  @spec profile_agents(actor(), String.t()) :: result()
  def profile_agents(actor, name) do
    with :ok <- require_platform_admin(actor),
         {:ok, profile} <- fetch_profile(name) do
      layers =
        case Extends.resolve(name) do
          {:ok, resolved} -> resolved.bundle.layers
          {:error, _reason} -> []
        end

      composed = compose_layers(layers)
      agents = effective_agents(composed)
      skills = effective_skills(composed)
      grants = Identity.grants_for_profile(name)
      rule = agent_rule_of(profile)
      # What a primary may hand work to is what exists: a subagent the rule excludes is
      # not on the pods, so it is not in anybody's list.
      subagents =
        for %{mode: "subagent", name: sub} <- agents, AgentRule.allows?(rule, sub), do: sub

      # The built-ins a bundle does not replace: the primaries a session may start as, and
      # the function agents the harness runs for a job of their own (mode `function`).
      offered =
        for builtin <- Bundles.builtin_primaries() ++ Bundles.builtin_functions(),
            not Enum.any?(agents, &(&1.name == builtin)),
            text = Bundles.builtin_definitions()[builtin],
            is_binary(text),
            row = agent_row(builtin, text, %{builtin: true}),
            not is_nil(row),
            do: row

      rows =
        for agent <- agents ++ offered do
          agent
          |> Map.put(:delegate, delegates(agent, subagents))
          |> Map.put(:teams, agent_teams(agent, name, grants))
          |> Map.put(:offered, AgentRule.allows?(rule, agent.name))
          |> Map.put(:loads, loads(agent, skills))
          |> Map.delete(:tools)
        end

      builtins =
        for {builtin, text} <- Enum.sort(Bundles.builtin_definitions()),
            row = agent_row(builtin, text, %{builtin: true}),
            not is_nil(row),
            do: Map.take(row, [:name, :mode, :description, :definition])

      {:ok,
       %{
         profile: name,
         channel: layers |> Bundles.Effective.channels() |> List.last(),
         agents: rows,
         skills: skills |> Enum.map(& &1.name) |> Enum.sort(),
         builtins: builtins,
         teams: grants |> Enum.map(& &1.team.name) |> Enum.sort(),
         # The profile's rule as it is in effect, and the names in it that match no agent
         # the profile has today: said rather than refused, since a bundle may gain one.
         rule: AgentRule.json(rule),
         unmatched:
           AgentRule.unmatched(rule, Enum.map(rows, & &1.name) ++ Bundles.builtin_agents())
       }}
    end
  end

  # The rule as the row holds it in effect, the chain's composed; `nil` where the profile
  # says nothing or holds one the put would have refused.
  defp agent_rule_of(%{spec: %{"agents" => rule}}) do
    case AgentRule.parse(rule) do
      {:ok, rule} -> rule
      {:error, _problems} -> nil
    end
  end

  defp agent_rule_of(_profile), do: nil

  # The agents of a chain's bundle in effect, each read as the harness reads its file, with
  # the profile and channel it came from. One that does not parse is left out: the bundle's
  # own check says so where it is published.
  defp compose_layers([]), do: nil
  defp compose_layers(layers), do: Bundles.Effective.compose(layers)

  defp effective_agents(nil), do: []

  defp effective_agents(composed) do
    from = for %{kind: "agents"} = entry <- composed.entries, into: %{}, do: {entry.name, entry}

    for %{"name" => agent, "definition" => text} <- List.wrap((composed.content || %{})["agents"]),
        is_binary(agent) and is_binary(text),
        source = Map.get(from, agent, %{}),
        row =
          agent_row(agent, text, %{
            builtin: false,
            from: Map.get(source, :from),
            channel: Map.get(source, :channel)
          }),
        not is_nil(row),
        do: row
  end

  # The skills of a chain's bundle in effect, each with the agents it opens itself to.
  defp effective_skills(nil), do: []

  defp effective_skills(composed) do
    for %{"name" => skill} = entry <- List.wrap((composed.content || %{})["skills"]),
        is_binary(skill),
        do: %{name: skill, agents: Document.skill_agents(entry)}
  end

  # The bundle's skills an agent may load, by the rule a pod loads them by: its own
  # `skills:` opens one, or the skill's `agents` names it. A team's grant narrows after.
  defp loads(agent, skills) do
    for(skill <- skills, Document.loads?(agent.name, agent.skills, skill), do: skill.name)
    |> Enum.sort()
  end

  defp agent_row(name, text, extra) do
    case AgentDefinition.parse(name, text) do
      {:ok, parsed} ->
        Map.merge(
          %{
            name: name,
            mode: Atom.to_string(parsed.mode),
            description: blank_nil(parsed.description),
            model: parsed.model,
            max_turns: parsed.max_turns,
            skills: parsed.skills,
            permissions:
              Map.new(parsed.permissions, fn {tool, p} -> {tool, Atom.to_string(p)} end),
            tools: parsed.tools,
            from: nil,
            channel: nil,
            definition: text
          },
          extra
        )

      {:error, _reason} ->
        nil
    end
  end

  defp blank_nil(text) when is_binary(text), do: if(String.trim(text) == "", do: nil, else: text)
  defp blank_nil(_text), do: nil

  defp delegates(%{mode: "primary", tools: tools}, subagents) do
    if tools == :all or "delegate" in List.wrap(tools), do: subagents, else: nil
  end

  defp delegates(_agent, _subagents), do: nil

  # A grant narrows the agents a session may start as; a function agent is none of those,
  # so every team the profile is granted to has it, unless the profile's rule took it.
  defp agent_teams(%{mode: "function"}, _profile, grants),
    do: grants |> Enum.map(&%{team: &1.team.name, may: true}) |> Enum.sort_by(& &1.team)

  defp agent_teams(%{name: agent}, profile, grants) do
    grants
    |> Enum.map(fn grant ->
      rows = Identity.entitlements_for(grant.team, profile)
      kept = Identity.Entitlement.resolve([agent], Identity.Entitlement.of_kind(rows, "agent"))
      %{team: grant.team.name, may: kept == [agent]}
    end)
    |> Enum.sort_by(& &1.team)
  end

  # Each size class with what it is for, as the console and a model both read it.
  @spec size_class_summaries() :: [map()]
  defp size_class_summaries do
    Enum.map(SizeClass.names(), fn name ->
      class = SizeClass.get(name)

      %{
        name: name,
        sessions_per_worker: class.sessions_per_pod,
        summary: class.summary
      }
    end)
  end

  @doc """
  Remove a profile. Its sessions become read-only rather than being erased.

  In GitOps mode a profile goes when its manifest leaves the repository, and this is
  refused as `managed_by_gitops` — with one exception: a row the cluster has no resource
  for (reported `missing`), which the plane had before it read the cluster. Deleting that
  deletes only the row, since nothing in the repository or the cluster holds it.
  """
  @spec profile_delete(actor(), String.t()) :: result()
  def profile_delete(actor, name) do
    with :ok <- require_platform_admin(actor),
         {:ok, profile} <- fetch_profile(name),
         :ok <- not_extended(profile),
         {:ok, removal} <- removal(actor, profile) do
      {:ok, _} = Audit.record(actor.subject, "profile.delete", name, comparable(profile))
      removal = removal.(profile)
      Fleet.delete_profile(name)

      {:ok, %{profile: name, deleted: true, provisioning: removal}}
    end
  end

  # A profile others extend stays while they do: taken away, each of them would lose every
  # field it has from it at once, and their pods would roll onto whatever was left. A name
  # is never changed in place, so a rename is a new profile and this delete.
  defp not_extended(profile) do
    case Extends.children(profile.name) do
      [] ->
        :ok

      children ->
        {:error,
         Error.new(:conflict, %{
           profile: profile.name,
           extended_by: children,
           reason:
             "#{Enum.join(children, ", ")} #{if length(children) == 1, do: "extends", else: "extend"} " <>
               "#{profile.name}: make #{if length(children) == 1, do: "it", else: "each"} extend " <>
               "another profile, or none, before deleting #{profile.name}"
         })}
    end
  end

  # How a profile leaves: through the cluster in direct mode; in GitOps mode only as a row
  # nothing holds, and otherwise not at all.
  defp removal(actor, profile) do
    cond do
      not Gitops.enabled?() ->
        {:ok, &unprovision(&1, actor)}

      match?(%{problem: "missing"}, Gitops.report("WorkerProfile", profile.name)) ->
        {:ok,
         fn profile ->
           :ok = Gitops.forget("WorkerProfile", profile.name)
           %{mode: :gitops, state: :row_deleted}
         end}

      true ->
        with :ok <- not_held_by_repository(actor, "profile.delete", profile.name) do
          {:ok, &unprovision(&1, actor)}
        end
    end
  end

  # The refusal every write to what a repository holds gets, recorded like the refused
  # break-glass login: the attempt is an event, and "somebody tried to change a profile
  # the repository holds" is one an administrator reading the trail should be able to
  # find next to the commits that did change it. By kind, for whatever else a repository
  # comes to hold. `reason` says it of one resource where the mode alone does not hold it:
  # a channel's bundle is a repository's only where a ConfigBundle names the channel.
  defp not_held_by_repository(actor, action, name, kind \\ "WorkerProfile", reason \\ nil) do
    if held_by_repository?(kind) do
      detail = %{"outcome" => "refused", "reason" => "managed_by_gitops"}
      {:ok, _} = Audit.record(actor.subject, action, name, detail)
      {:error, Gitops.held(kind, name, reason)}
    else
      :ok
    end
  end

  # A trigger is a repository's only where the deployment left the triggers there; every
  # other kind is wherever the plane is in gitops mode.
  defp held_by_repository?("Trigger"), do: Gitops.triggers_held?()
  defp held_by_repository?(_kind), do: Gitops.enabled?()

  @doc """
  Every machine registered to a profile, and whether each has ever been seen.

  `Troupe.Plane.Fleet.Hosts` has existed since R6 and nothing called it: a host could be
  registered by a function in the plane and by no person anywhere, which made the
  single-machine case a feature the code had and the product did not.

  "Registered and never seen" is its own state and is the one somebody needs. A host that
  has never enrolled is a worker somebody has not installed yet; one that enrolled and went
  quiet is a machine that is off, or a secret that was rotated out from under it.
  """
  @spec hosts_list(actor(), String.t()) :: result()
  def hosts_list(actor, profile) do
    with :ok <- require_platform_admin(actor),
         {:ok, _profile} <- fetch_profile(profile) do
      {:ok, profile |> Fleet.Hosts.for_profile() |> Enum.map(&host_summary/1)}
    end
  end

  # What `host_register/3` takes of a machine, and what `admin.host.register`'s schema
  # declares. The rest of the row — its id, its place in the profile, its secret, who
  # registered it, whether and when it enrolled — is the plane's to write.
  @host_keys ~w(name address)

  @doc "The fields of a machine `admin.host.register` takes, as its schema declares them."
  @spec host_keys() :: [String.t()]
  def host_keys, do: @host_keys

  @doc """
  Register a machine against a profile, and mint the secret it enrols with.

  **The secret crosses once.** It is returned here, shown once, and stored only as a hash —
  the same discipline a service principal's is held to, for the same reason: a secret the
  plane could show twice is a secret the plane is keeping.

  The profile decides what the host may run, which is how a machine outside the cluster is
  bound to a policy at all: enrolment proves the host is *this* host of *that* profile, and
  the profile's grants decide the rest. A host registered against a profile no substrate
  enforces is why `allow_unenforced_workers` exists.

  **And the CA it pins.** The answer carries `ca`, the PEM of the CA that signed the
  control port's certificate: the machine dials with TLS, trusts that CA and nothing else
  for the channel, and its secret never crosses it in plaintext. A plane whose control
  port has no certificate registers nothing, since a secret it minted could never be used.
  """
  @spec host_register(actor(), String.t(), map()) :: result()
  def host_register(actor, profile, attrs) do
    attrs = settable(attrs, @host_keys)

    with :ok <- require_platform_admin(actor),
         {:ok, _profile} <- fetch_profile(profile),
         {:ok, ca} <- control_ca() do
      # Who registered it, from the actor rather than from the caller: a field a client
      # filled in is a field a client can put somebody else's name in.
      attrs = Map.put(attrs, "registered_by", actor.subject)

      case Fleet.Hosts.register(profile, attrs) do
        {:ok, host, secret} ->
          {:ok, _} =
            Audit.record(actor.subject, "host.register", "#{profile}/#{host.name}", %{
              "profile" => profile,
              "address" => host.address
            })

          {:ok, host |> host_summary() |> Map.merge(%{secret: secret, ca: ca})}

        {:error, %Ecto.Changeset{} = changeset} ->
          {:error, invalid(changeset)}

        {:error, reason} ->
          {:error, Error.new(:invalid_params, %{reason: inspect(reason)})}
      end
    end
  end

  # The control port's CA, which a machine pins; without one no machine can enrol.
  defp control_ca do
    case TLS.ca() do
      {:ok, ca} -> {:ok, ca}
      {:error, why} -> {:error, Error.new(:unavailable, %{reason: why})}
    end
  end

  @doc """
  Mint a new secret for a host, keeping the host.

  The id has to survive: a rotation that made a new row would leave the new secret naming a
  host nothing knows about, which is indistinguishable from a rotation that did not take.
  The old secret stops working the moment this returns. The answer carries the CA as
  registering does, which is how a machine registered before the control port had TLS
  gets it.
  """
  @spec host_rotate(actor(), String.t(), String.t()) :: result()
  def host_rotate(actor, profile, name) do
    with :ok <- require_platform_admin(actor),
         {:ok, host} <- fetch_host(profile, name),
         {:ok, ca} <- control_ca() do
      {:ok, rotated, secret} = Fleet.Hosts.rotate(host, actor.subject)
      {:ok, _} = Audit.record(actor.subject, "host.rotate", "#{profile}/#{name}", %{})
      {:ok, rotated |> host_summary() |> Map.merge(%{secret: secret, ca: ca})}
    end
  end

  @doc """
  Stop a machine enrolling, or let it again.

  Disabling does not reach the machine — nothing here can — so what it does is refuse the
  next enrolment and every one after it. A worker already connected keeps its sessions
  until it is drained, which is the same sequence a pod gets and for the same reason.
  """
  @spec host_set_enabled(actor(), String.t(), String.t(), boolean()) :: result()
  def host_set_enabled(actor, profile, name, enabled?) do
    with :ok <- require_platform_admin(actor),
         {:ok, host} <- fetch_host(profile, name) do
      host |> Fleet.Hosts.set_enabled(enabled?) |> recorded(actor, profile, name, enabled?)
    end
  end

  defp recorded({:ok, host}, actor, profile, name, enabled?) do
    action = if enabled?, do: "host.enable", else: "host.disable"
    {:ok, _} = Audit.record(actor.subject, action, "#{profile}/#{name}", %{})
    {:ok, host_summary(host)}
  end

  defp recorded({:error, :not_found}, _actor, profile, name, _enabled?) do
    {:error, Error.new(:not_found, %{profile: profile, host: name})}
  end

  defp fetch_host(profile, name) do
    case Fleet.Hosts.by_name(profile, name) do
      nil -> {:error, Error.new(:not_found, %{profile: profile, host: name})}
      host -> {:ok, host}
    end
  end

  # Never the hash and never the salt: what a machine is, and whether it has ever arrived.
  defp host_summary(host) do
    %{
      name: host.name,
      profile: host.profile,
      address: host.address,
      enabled: host.enabled,
      registered_at: host.inserted_at,
      last_enrolled_at: host.last_enrolled_at,
      # Three states rather than two, for the reason a principal has three: a machine
      # nobody has installed the worker on yet is a different job from one that is off.
      state: host_state(host)
    }
  end

  defp host_state(%{enabled: false}), do: :disabled
  defp host_state(%{last_enrolled_at: nil}), do: :never_seen
  defp host_state(_host), do: :enrolled

  @doc "Drain a pod, returning what it was holding."
  @spec pod_drain(actor(), String.t()) :: result()
  def pod_drain(actor, worker_id) do
    with :ok <- require_platform_admin(actor),
         %Worker{} = worker <- Fleet.get_worker(worker_id) do
      {:ok, _} =
        Audit.record(actor.subject, "pod.drain", worker.pod_name, %{"profile" => worker.profile})

      case Drain.pod(worker) do
        {:ok, report} -> {:ok, report}
        {:error, reason} -> {:error, Error.new(:unavailable, %{reason: inspect(reason)})}
      end
    else
      nil -> {:error, Error.new(:not_found, %{worker_id: worker_id})}
      other -> other
    end
  end

  # -- artifacts --------------------------------------------------------------

  @doc """
  Published artifacts, newest first, for the administrators' table: every one for a
  platform admin, private ones too, since taking one down is theirs; for a team admin, the
  artifacts of the teams they administer (`team:<name>`). Never what one holds.
  """
  @spec artifacts_list(actor()) :: result()
  def artifacts_list(actor) do
    with :ok <- require_admin(actor) do
      {:ok, Artifacts.admin_list(if(actor.role == :platform_admin, do: :all, else: actor.teams))}
    end
  end

  @doc """
  One artifact's page for the administrator who may take it down (`Artifacts.admin_get/3`):
  its versions, who it is shared with, its links and its comments, a person's private one
  too, never what it holds. Audited as `artifact.read`, so whose page an administrator read
  is in the trail.
  """
  @spec artifact_get(actor(), String.t()) :: result()
  def artifact_get(actor, id) do
    with :ok <- require_admin(actor),
         %Identity.User{} = user <- Identity.get_user(actor.subject) do
      Artifacts.admin_get(id, user, platform_admin?: actor.role == :platform_admin)
    else
      nil -> {:error, Error.new(:not_found, %{id: id})}
      other -> other
    end
  end

  @doc """
  Take an artifact down: every version and byte, and its links stop opening. A platform
  admin's for any artifact, a team admin's for their team's; another's is not there.
  Audited as `artifact.delete` with `by: takedown`.
  """
  @spec artifact_takedown(actor(), String.t()) :: result()
  def artifact_takedown(actor, id) do
    with :ok <- require_admin(actor),
         %Identity.User{} = user <- Identity.get_user(actor.subject) do
      Artifacts.delete(id, user, platform_admin?: actor.role == :platform_admin)
    else
      nil -> {:error, Error.new(:not_found, %{id: id})}
      other -> other
    end
  end

  # -- teams ------------------------------------------------------------------

  @doc "Teams, with their grants, budgets, volumes and retention."
  @spec teams_list(actor()) :: result()
  def teams_list(actor) do
    with :ok <- require_admin(actor) do
      {:ok, Enum.map(visible_teams(actor), &team_detail/1)}
    end
  end

  # What `team_update/3` sets, and what `admin.team.update`'s schema declares: the team's
  # own settings. The team's changeset casts its whole row, which also holds its name, the
  # group it was enabled from, and when and by whom; an update takes the settings and
  # leaves the rest of what it is sent, as the other admin methods leave a key they do not
  # declare. Either admin sets these for a team they administer, within the ladder, except
  # `allow_unenforced_workers`, which is a platform admin's (`may_set_unenforced/2`).
  # `github` is the repositories the team's sessions may name and its fix loop's caps,
  # read by `GitHub.Policy.read_team/2` over what the team has, key by key.
  @team_keys ~w(budget_micros budget_period idle_timeout_seconds cache_eviction_days) ++
               ~w(erase_after_days members_may_control pins_allowed volume_size) ++
               ~w(volume_storage_class allow_unenforced_workers github remote_offering_allowed) ++
               ~w(artifact_quota_bytes members_may_schedule)

  @doc "The fields of a team `admin.team.update` sets, as its schema declares them."
  @spec team_keys() :: [String.t()]
  def team_keys, do: @team_keys

  # The entries of `attrs` whose keys are among `keys`, keyed by string whether they came
  # as atoms from a form or as strings from JSON. What a handler that writes a row takes of
  # what it is sent, rather than handing all of it to a changeset that casts the whole row.
  defp settable(attrs, keys) when is_map(attrs) do
    for {key, value} <- attrs, to_string(key) in keys, into: %{}, do: {to_string(key), value}
  end

  defp settable(_attrs, _keys), do: %{}

  @doc """
  Make an identity-provider group a team.

  Groups are created just by being seen at login, so this is the step that turns "these
  people exist" into "these people may use Troupe" — which is why it is a platform
  admin's and not a team admin's.

  A name another team already has is refused unless `link` is true: under it, the group
  would be linked into that team and the team's settings changed, which is a different act
  from making a team. Enabling a team's own group again is the same team, as it always was,
  and changes none of its settings: one sent that differs from the team's is refused as
  well, unless `link` is true, since changing a team is `team_update/3`. A team that is
  there already takes only the settings sent; the plane's defaults are a new team's.
  """
  @spec team_enable(actor(), String.t(), map(), boolean() | nil) :: result()
  def team_enable(actor, group_id, attrs \\ %{}, link \\ false) do
    with :ok <- require_platform_admin(actor),
         %Identity.Group{} = group <- Identity.get_group(group_id),
         {:ok, existing} <- not_another_team(group, attrs, link == true),
         :ok <- team_github_unlocked(actor, "team.enable", group_id, attrs),
         {:ok, attrs} <- read_team_github(attrs, existing && existing.github),
         :ok <- same_settings(existing, group, attrs, link == true),
         # The settings sent are held to the rungs above the team as an update's are; the
         # plane's defaults for a new team are the platform's own and need no check.
         :ok <- within_the_ladder(existing, settable(attrs, @team_keys)) do
      # Its name and its settings. The group it is enabled from, and when and by whom, are
      # the record of this call, written by it.
      sent = settable(attrs, ["name" | @team_keys])

      attrs =
        if(existing, do: sent, else: Map.merge(team_defaults(), sent))
        |> Map.put("enabled_by", actor.subject)

      case Identity.enable_team(group, attrs) do
        {:ok, team} ->
          {:ok, _} = Audit.record(actor.subject, "team.enable", team.name, %{"group" => group_id})
          {:ok, team_detail(team)}

        {:error, changeset} ->
          {:error, Error.new(:invalid_params, changeset_reason(changeset))}
      end
    else
      nil -> {:error, Error.new(:not_found, %{group: group_id})}
      other -> other
    end
  end

  # The name the team would have, against the teams there are: free, the group's own team
  # already, or another team's, which only `link` takes. A name that is not a string is
  # the changeset's to refuse.
  defp not_another_team(group, attrs, link?) do
    name = Identity.team_name(group, settable(attrs, ["name"]))
    drawing = group |> Identity.teams_drawing_from() |> Enum.map(& &1.id)

    case is_binary(name) && Identity.get_team(name) do
      none when none in [nil, false] ->
        {:ok, nil}

      %Identity.Team{id: id} = team ->
        if link? or id in drawing do
          {:ok, team}
        else
          {:error,
           Error.new(:conflict, %{
             team: team.name,
             group: group.external_id,
             reason:
               "#{team.name} is already a team: enabling #{group.external_id} under its name " <>
                 "would link the group into it and change its settings. Send link: true to " <>
                 "mean that, or give the team another name."
           })}
        end
    end
  end

  # Enabling a team's group again changes nothing: a setting sent that is not the team's
  # already is refused by name rather than written without a word, as cast by the team's
  # own changeset, so `"5"` from a form and `5` from JSON are the same answer.
  defp same_settings(nil, _group, _attrs, _link?), do: :ok
  defp same_settings(_team, _group, _attrs, true), do: :ok

  defp same_settings(team, group, attrs, false) do
    changed =
      team
      |> Identity.Team.changeset(settable(attrs, @team_keys))
      |> Map.get(:changes)
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.sort()

    if changed == [] do
      :ok
    else
      {:error,
       Error.new(:conflict, %{
         team: team.name,
         group: group.external_id,
         settings: changed,
         reason:
           "#{team.name} is a team already, and enabling #{group.external_id} again changes " <>
             "none of its settings: change #{Enum.join(changed, ", ")} with " <>
             "admin.team.update, or send link: true to mean it here."
       })}
    end
  end

  # A refused changeset as a sentence per field rather than an inspected keyword list. A
  # console shows `reason` beside the form, and `[name: {"must be…", [validation:
  # :format]}]` is a thing to be decoded before it is a thing to be fixed.
  defp changeset_reason(changeset) do
    errors =
      Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
        Enum.reduce(opts, message, fn {key, value}, acc ->
          String.replace(acc, "%{#{key}}", to_string(value))
        end)
      end)

    reason =
      Enum.map_join(errors, "; ", fn {field, messages} ->
        "#{field}: #{Enum.join(messages, ", ")}"
      end)

    %{reason: reason, fields: Map.keys(errors)}
  end

  # What a team starts with, from the platform's settings rather than from the schema's
  # defaults. The schema still has defaults — a team created by a migration or a test has
  # to be some shape — but a platform that has decided every new team gets a $500 ceiling
  # should not have to remember to set it on each one. In `Settings` because the SCIM
  # connector enables teams too, and a team should start the same way whoever made it.
  defp team_defaults, do: Settings.team_defaults()

  @doc "Change a team's budget, retention or default visibility."
  @spec team_update(actor(), String.t(), map()) :: result()
  def team_update(actor, name, attrs) do
    attrs = settable(attrs, @team_keys)

    with {:ok, team} <- fetch_team(actor, name),
         :ok <- team_github_unlocked(actor, "team.update", name, attrs),
         {:ok, attrs} <- read_team_github(attrs, team.github),
         :ok <- may_set_unenforced(actor, attrs),
         :ok <- still_allowed(team, attrs),
         # Before the changeset, so a widening attempt is refused with the ceiling
         # quoted rather than clamped. An administrator whose form accepted a number the
         # plane is not using has been told a lie by something that knew better.
         :ok <- within_the_ladder(team, attrs) do
      before = comparable(team)

      case Identity.update_team(team, attrs) do
        {:ok, updated} ->
          changes = Audit.diff(before, comparable(updated))
          {:ok, _} = Audit.record(actor.subject, "team.update", name, changes)
          reproject(updated, changes, actor)
          {:ok, %{team: team_detail(updated), changes: changes}}

        {:error, changeset} ->
          {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
      end
    end
  end

  # In GitOps mode a team's `github` is what the `GitHubApp` resource says of the team, as
  # the App's own settings are: a change to it is a commit there.
  defp team_github_unlocked(actor, action, name, attrs) do
    if Enum.any?(attrs, fn {key, _value} -> to_string(key) == "github" end),
      do: not_held_by_repository(actor, action, name, GitopsGitHubApp.kind()),
      else: :ok
  end

  # A team's `github`, sent as the keys to change, laid over what the team has and checked
  # whole: a repository that is not `owner/name` or `owner/*`, or a cap that is not a
  # whole number, is refused by name with nothing written.
  defp read_team_github(attrs, current) when is_map(attrs) do
    case Enum.find(attrs, fn {key, _value} -> to_string(key) == "github" end) do
      nil ->
        {:ok, attrs}

      {key, sent} ->
        case GitHubPolicy.read_team(current, sent) do
          {:ok, github} ->
            {:ok, attrs |> Map.delete(key) |> Map.put("github", github)}

          {:error, %{field: field, reason: reason}} ->
            {:error, Error.new(:invalid_params, %{field: field, reason: reason})}
        end
    end
  end

  defp read_team_github(attrs, _current), do: {:ok, attrs}

  defp within_the_ladder(team, attrs) do
    case Ladder.check(team, Map.new(attrs)) do
      :ok ->
        :ok

      {:error, refusal} ->
        {:error,
         Error.new(:forbidden, %{
           field: to_string(refusal.field),
           asked: refusal.asked,
           ceiling: refusal.ceiling,
           decided_by: refusal.rung,
           # The ceiling again in the unit the platform's setting is read in (its row in the
           # settings table: an idle timeout in minutes, a retention in days), with that unit
           # beside it, and the sentence a person reads: the console's preview words the same
           # sentence from the same ceiling, so the warning before Apply and the refusal after
           # it say one thing. `ceiling` stays the team field's own value, in seconds or days.
           limit: in_setting_unit(refusal.key, refusal.ceiling),
           unit: limit_unit(refusal.key),
           reason: limit_refusal(refusal.field, refusal.asked, refusal.ceiling)
         })}
    end
  end

  defp limit_unit(key), do: key |> Settings.naming() |> Map.get(:unit) |> to_string()

  # A ceiling kept in seconds, said in minutes where the setting is read in minutes: whole
  # where it divides, else to the second as a fraction of a minute.
  defp in_setting_unit(key, ceiling) when is_integer(ceiling) do
    case Settings.naming(key).unit do
      :minutes when rem(ceiling, 60) == 0 -> div(ceiling, 60)
      :minutes -> Float.round(ceiling / 60, 6)
      _unit -> ceiling
    end
  end

  defp in_setting_unit(_key, ceiling), do: ceiling

  # In the console's words for a limit: a length of time as hours, minutes and seconds
  # leaving out what is nought, days counted, a permission by what it lets members do.
  defp limit_refusal(:idle_timeout_seconds, asked, ceiling),
    do:
      "The platform allows at most #{Words.duration(ceiling * 1000)} idle; #{Words.duration(asked * 1000)} is more than that."

  defp limit_refusal(:cache_eviction_days, asked, ceiling),
    do:
      "The platform allows at most #{Words.count(ceiling, "day")} for a sleeping session's cache; #{Words.count(asked, "day")} is more than that."

  defp limit_refusal(:erase_after_days, asked, ceiling),
    do:
      "The platform allows at most #{Words.count(ceiling, "day")} before a session is erased; #{Words.count(asked, "day")} is more than that."

  defp limit_refusal(:pins_allowed, _asked, _ceiling),
    do: "The platform does not let members pin a session; a team may not turn it on."

  defp limit_refusal(:members_may_schedule, _asked, _ceiling),
    do: "The platform does not let members turn on a proposed trigger; a team may not turn it on."

  defp limit_refusal(:members_may_control, _asked, _ceiling),
    do: "The platform does not let members steer a team session; a team may not turn it on."

  defp limit_refusal(field, asked, ceiling),
    do: "The platform allows at most #{ceiling} for #{field}; #{asked} is more than that."

  # A team admin may set everything else about their team and not this one: a flag a team
  # could give itself is not a decision anybody made about that team. Refused rather than
  # dropped, because a form that accepted the value and ignored it would be the lie this
  # module keeps refusing to tell.
  defp may_set_unenforced(%{role: :platform_admin}, _attrs), do: :ok

  defp may_set_unenforced(_actor, attrs) do
    if is_nil(unenforced_attr(attrs)) do
      :ok
    else
      {:error,
       Error.new(:forbidden, %{
         field: "allow_unenforced_workers",
         reason: "only a platform admin decides whether a team may run where nothing is enforced"
       })}
    end
  end

  # Taking the permission back while the team still holds a grant that needed it would
  # leave the grant standing and the permission gone, which is the state the check at grant
  # time exists to make impossible. The profiles are named, because the repair is to revoke
  # them and the person doing it has to know which.
  defp still_allowed(team, attrs) do
    case unenforced_attr(attrs) do
      false ->
        case unenforced_grants(team) do
          [] ->
            :ok

          profiles ->
            {:error,
             Error.new(:forbidden, %{
               team: team.name,
               profiles: profiles,
               reason:
                 "this team is granted " <>
                   Enum.join(profiles, ", ") <>
                   ", which no substrate enforces; revoke them first"
             })}
        end

      _unchanged_or_true ->
        :ok
    end
  end

  defp unenforced_grants(team) do
    for grant <- Identity.grants_for_team(team),
        profile = Fleet.get_profile(grant.profile),
        not is_nil(profile),
        Provisioner.unenforced?(profile),
        do: grant.profile
  end

  # A form sends `"on"` and nothing at all; a JSON-RPC caller sends a boolean. `nil` means
  # this update does not mention the flag, which is not the same as setting it to false.
  #
  # Wrapped in a tuple on the way out, because the value this looks for is very often
  # `false` and `Enum.find_value/2` reads a `false` result as *not found* — which made
  # clearing the flag indistinguishable from an update that never mentioned it, and left
  # the one case both checks here exist for silently unchecked.
  defp unenforced_attr(attrs) do
    attrs
    |> Enum.find_value(fn {key, value} ->
      if to_string(key) == "allow_unenforced_workers", do: {:set, coerce_flag(value)}
    end)
    |> case do
      {:set, flag} -> flag
      nil -> nil
    end
  end

  defp coerce_flag(value) when is_boolean(value), do: value
  defp coerce_flag("on"), do: true
  defp coerce_flag("true"), do: true
  defp coerce_flag("false"), do: false
  defp coerce_flag(_other), do: nil

  @doc """
  Every group the identity provider has told this plane about.

  What an administrator links a team to. Mirrored, never authored: this list is what SCIM
  pushed or what somebody's `groups` claim created at login, and a group absent from it is
  a group nobody from has signed in yet.

  Each says whether a team draws on it (`linked`) and when it last arrived in a sign-in
  (`last_seen_at`, empty for one only SCIM pushed), so a group the provider has started
  sending is a name to choose from rather than an identifier to guess. Being listed grants
  nothing: a group's people reach nothing until a team links it and is granted a profile.
  """
  @spec groups_list(actor()) :: result()
  def groups_list(actor) do
    with :ok <- require_admin(actor) do
      alike = groups_alike()
      linked = Identity.linked_group_ids()

      {:ok,
       Enum.map(Identity.list_groups(), fn group ->
         %{
           external_id: group.external_id,
           display_name: group.display_name,
           looks_duplicated: Map.get(alike, group.external_id),
           linked: MapSet.member?(linked, group.id),
           last_seen_at: group.last_seen_at
         }
       end)}
    end
  end

  # A group that looks like another one held twice says so, with the mismatch it most
  # likely comes from, so whoever links a team to it can pick the one that stays.
  defp groups_alike do
    for set <- Identity.group_lookalikes(), group <- set.groups, into: %{} do
      others = for other <- set.groups, other != group, do: other.external_id
      {group.external_id, %{others: others, likely: set.likely}}
    end
  end

  @doc """
  People and groups that look like one held twice, with the mismatch each most likely
  comes from.

  The same email or display name under different keys: a sign-in and a SCIM push that
  name somebody differently, or a groups claim that names a group by its name while SCIM
  uses its id. Nothing is merged on this evidence, since only the provider knows; the
  answer says what to make agree there. Rows that share an `externalId` are not here, as
  the plane holds one row per `externalId` and merged those when it upgraded.
  """
  @spec identity_duplicates(actor()) :: result()
  def identity_duplicates(actor) do
    with :ok <- require_platform_admin(actor), do: {:ok, Identity.lookalikes()}
  end

  @doc """
  Settle a pair `admin.identity.duplicates` lists by `external_id`: the row SCIM gave
  `subject` as its `externalId` (`row`) is that person's, whatever the email and username
  said.

  A platform admin's, typed to confirm by the subject, since it hands a row, with its
  sessions, shares and administration, to whoever signs in under that subject. The row a
  sign-in made under the subject is folded into SCIM's, which takes the subject; with none
  there, the next push or sign-in adopts SCIM's row (`Identity.settle/2`). Audited as
  `person.adopt`, with the ids and subjects and any key-manager name left behind.
  """
  @spec identity_adopt(actor(), String.t(), String.t()) :: result()
  def identity_adopt(actor, row, subject) do
    with :ok <- require_platform_admin(actor),
         {:ok, detail} <- settle(row, subject) do
      detail = Map.put(detail, "via", "admin")
      {:ok, _} = Audit.record(actor.subject, "person.adopt", subject, detail)

      Logger.info(
        "troupe plane: #{actor.subject} settled #{subject} on the row SCIM gave it (#{row})" <>
          if(detail["folded"], do: ", folding #{detail["folded"]["id"]} into it", else: "")
      )

      {:ok, detail}
    end
  end

  defp settle(row, subject) when is_binary(row) and is_binary(subject) do
    case Identity.settle(row, subject) do
      {:ok, detail} ->
        {:ok, detail}

      {:error, :settled} ->
        {:error,
         Error.new(:not_found, %{
           reason:
             "no refused adoption of #{subject} by row #{row} stands: it is settled, or the row is gone"
         })}

      {:error, {:named_by_scim, other}} ->
        {:error,
         Error.new(:invalid_params, %{
           reason:
             "the row under #{subject} is SCIM's for externalId #{other.external_id}, somebody else, and is not folded into another person"
         })}
    end
  end

  defp settle(_row, _subject),
    do: {:error, Error.new(:invalid_params, %{missing: "row and subject"})}

  @doc """
  Draw a team's members from one more identity-provider group.

  Membership is still never typed here. What this adds is *which groups count*; who is in
  them stays the provider's answer, arriving by SCIM or in a `groups` claim at login. A
  person in two of a team's groups is in the team once.
  """
  @spec team_link(actor(), String.t(), String.t()) :: result()
  def team_link(actor, name, group_id) do
    with :ok <- require_platform_admin(actor),
         {:ok, team} <- fetch_team(actor, name),
         %Identity.Group{} = group <- Identity.get_group(group_id) do
      {:ok, _link} = Identity.link_group(team, group, actor.subject)
      {:ok, _} = Audit.record(actor.subject, "team.link", name, %{"group" => group_id})

      {:ok, %{team: name, group: group_id, members: length(Identity.members_of_team(team))}}
    else
      nil -> {:error, Error.new(:not_found, %{group: group_id})}
      other -> other
    end
  end

  @doc """
  What unlinking a group would do, before anybody does it.

  The count comes first, like every other irreversible action. Somebody unlinking a group
  is usually right about which group and often wrong about how many people are in the
  team *only* through it — which is the number this answers and the one worth putting in
  front of them.

  Sessions do not move. A session's team is recorded at create and stays; unlinking
  changes who may open it, not what it belongs to. People assume that the other way round,
  so the answer says how many sessions those people can currently open.
  """
  @spec team_unlink_preview(actor(), String.t(), String.t()) :: result()
  def team_unlink_preview(actor, name, group_id) do
    with :ok <- require_platform_admin(actor),
         {:ok, team} <- fetch_team(actor, name),
         %Identity.Group{} = group <- Identity.get_group(group_id) do
      {:ok, Identity.unlink_effect(team, group)}
    else
      nil -> {:error, Error.new(:not_found, %{group: group_id})}
      other -> other
    end
  end

  @doc """
  Stop drawing a team's members from a group.

  Destructive, and confirmed by typing the group's identifier. What it removes is access
  for everybody who was in the team only through this group; `team_unlink_preview/3` says
  how many that is and is meant to be shown first.
  """
  @spec team_unlink(actor(), String.t(), String.t()) :: result()
  def team_unlink(actor, name, group_id) do
    with :ok <- require_platform_admin(actor),
         {:ok, team} <- fetch_team(actor, name),
         %Identity.Group{} = group <- Identity.get_group(group_id) do
      effect = Identity.unlink_effect(team, group)
      :ok = Identity.unlink_group(team, group)
      {:ok, _} = Audit.record(actor.subject, "team.unlink", name, effect)

      {:ok, effect}
    else
      nil -> {:error, Error.new(:not_found, %{group: group_id})}
      other -> other
    end
  end

  @doc """
  What removing a team would take with it, before anybody does it.

  A team is the thing its grants, administrators, service principals, triggers and group
  links hang off, and every one of them goes with the row. Its sessions are the one thing
  that stays: a session's team is recorded at create and the column is nulled, so the
  transcripts survive as sessions with no team, listed on the Sessions screen as what they
  are. The preview says all of that in numbers, because "delete team" reads as tidying up
  and three triggers that fire nightly is not tidy.
  """
  @spec team_disable_preview(actor(), String.t()) :: result()
  def team_disable_preview(actor, name) do
    with :ok <- require_platform_admin(actor),
         {:ok, team} <- fetch_team(actor, name) do
      {:ok, disable_effect(team)}
    end
  end

  @doc """
  Stop a group of people being a team.

  Destructive, confirmed by typing the team's name. Every grant is revoked first, the way
  `team_revoke/3` does it — the team's sessions on each profile go read-only and the
  profile's projection of who may use it is re-rendered — and then the row goes, taking
  the administrators, principals, triggers, webhook notification channels (their signing
  keys too) and group links with it. The people stay people, the groups stay groups, and
  the sessions stay sessions with no team.
  `team_disable_preview/2` says how many of each and is meant to be shown first.
  """
  @spec team_disable(actor(), String.t()) :: result()
  def team_disable(actor, name) do
    with :ok <- require_platform_admin(actor),
         {:ok, team} <- fetch_team(actor, name) do
      effect = disable_effect(team)

      for profile <- effect.grants do
        :ok = Identity.revoke(team, profile)
        project(profile, actor)
      end

      # Triggers before the row. A principal cannot go while a trigger revision names it
      # — that restriction is deliberate and this is not the place to lift it — and the
      # team's principals go with the team, so the triggers have to be gone first.
      Enum.each(Triggers.list(team), &Triggers.delete/1)
      :ok = NotificationChannels.delete_of_team(team, actor.subject)

      case Identity.disable_team(team) do
        {:ok, _team} ->
          {:ok, _} = Audit.record(actor.subject, "team.disable", name, Map.delete(effect, :confirm))
          {:ok, effect}

        {:error, changeset} ->
          {:error, Error.new(:internal_error, %{reason: inspect(changeset.errors)})}
      end
    end
  end

  defp disable_effect(team) do
    %{
      team: team.name,
      groups: Enum.map(Identity.links_of(team), & &1.group.external_id),
      members: length(Identity.members_of_team(team)),
      grants: Enum.map(Identity.grants_for_team(team), & &1.profile),
      admins: Identity.admins_of(team),
      principals: Enum.map(Principals.list(team), & &1.subject),
      triggers: Enum.map(Triggers.list(team), & &1.name),
      # Not removed. A session's team is fixed at create and the column is nulled, so
      # these stay readable with no team rather than going with it.
      sessions_kept: Sessions.count_for_team(team),
      # What the typed confirmation has to match, in the answer rather than assumed by
      # the surface: the MCP tool and the dialog are one rule in two renderings.
      confirm: team.name
    }
  end

  # A grant's options. The team and the profile are this function's own arguments, which
  # the checks below are asked of, so a key naming either is left out with the rest of the
  # grant's row.
  @grant_keys ~w(volume_mode entitlements)

  @doc "Give a team access to a profile."
  @spec team_grant(actor(), String.t(), String.t(), map()) :: result()
  def team_grant(actor, name, profile, attrs \\ %{}) do
    attrs = settable(attrs, @grant_keys)

    with :ok <- require_platform_admin(actor),
         {:ok, team} <- fetch_team(actor, name),
         :ok <- enforced_enough(team, profile),
         before <- entitlement_names(team, profile),
         {:ok, _grant} <- granted(team, profile, Map.put(attrs, "granted_by", actor.subject)) do
      detail = grant_detail(profile, Audit.diff(before, entitlement_names(team, profile)))

      {:ok, _} = Audit.record(actor.subject, "team.grant", name, detail)
      project(profile, actor)

      {:ok, team_detail(team)}
    end
  end

  # A profile whose substrate does not enforce, granted to a team nobody has said may
  # run there. Refused rather than warned about, and the refusal lists *which* guarantees
  # are missing: "unenforced" is not a useful thing to tell somebody deciding whether
  # their team's work may run on somebody's build box.
  #
  # This is deliberate friction. The feature exists so a developer with one laptop can use
  # the product, and it is not a way around the policy — a console that softened this
  # would be the most dangerous thing in the console.
  defp enforced_enough(team, profile_name) do
    profile = Fleet.get_profile(profile_name)

    cond do
      # A grant to a profile that does not exist is the grant path's business, not this
      # check's, and answering `:ok` here leaves that refusal where it already is.
      is_nil(profile) -> :ok
      # Missing a guarantee with something weaker in its place is not this: Kubernetes
      # without Cilium still enforces the allowlist at admission. The console says what
      # such a profile lacks; the friction is for substrates with nothing there at all.
      not Provisioner.unenforced?(profile) -> :ok
      team.allow_unenforced_workers -> :ok
      true -> unenforced_refusal(team, profile)
    end
  end

  defp unenforced_refusal(team, profile) do
    missing = profile |> Provisioner.missing() |> Enum.map(&to_string/1)

    {:error,
     Error.new(:forbidden, %{
       profile: profile.name,
       provisioner: profile.provisioner,
       missing: missing,
       team: team.name,
       reason:
         "this substrate does not provide " <>
           Enum.join(missing, ", ") <>
           "; a platform admin must allow unenforced workers for this team first"
     })}
  end

  # An unchanged entitlement list is not a change, and an audit row that recorded one
  # every time somebody adjusted a volume mode would bury the times it did move.
  defp grant_detail(profile, changes) when changes == %{}, do: %{"profile" => profile}

  defp grant_detail(profile, changes) do
    %{"profile" => profile, "entitlements" => changes}
  end

  defp granted(team, profile, attrs) do
    case Identity.grant(team, profile, attrs) do
      {:ok, grant} -> {:ok, grant}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, invalid(changeset)}
      {:error, reason} -> {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
    end
  end

  # A diff of entitlement names is a diff of names, so nothing about redaction changes.
  # Grouped by kind, because that is how the editor shows them and how an admin reading
  # the audit row six weeks later will be thinking about them.
  defp entitlement_names(team, profile) do
    team
    |> Identity.entitlements_for(profile)
    |> Enum.group_by(& &1.kind, &"#{&1.mode}:#{&1.name}")
    |> Map.new(fn {kind, names} -> {kind, Enum.sort(names)} end)
  end

  defp invalid(%Ecto.Changeset{} = changeset) do
    Error.new(:invalid_params, %{reason: inspect(changeset.errors)})
  end

  @doc "Take it away. The team's sessions on that profile become read-only."
  @spec team_revoke(actor(), String.t(), String.t()) :: result()
  def team_revoke(actor, name, profile) do
    with :ok <- require_platform_admin(actor),
         {:ok, team} <- fetch_team(actor, name) do
      :ok = Identity.revoke(team, profile)
      {:ok, _} = Audit.record(actor.subject, "team.revoke", name, %{"profile" => profile})
      project(profile, actor)

      {:ok, team_detail(team)}
    end
  end

  # -- sessions ---------------------------------------------------------------

  @doc """
  Session metadata, and only metadata.

  There is no admin method that returns events. Reading what a session said requires
  being on its ACL, and this module has nothing that could be made to do it.
  """
  @spec sessions_list(actor(), keyword()) :: result()
  def sessions_list(actor, opts \\ []) do
    with :ok <- require_admin(actor),
         {:ok, opts} <- team_filter(actor, opts) do
      sessions = Sessions.for_admin(actor, team_ids(actor), opts)
      # Whether each running pod session's last turn read the memory in force for it now.
      standing = Memory.standing(sessions)
      # The bundle each session's last turn on a pod ran with, and whether that is its
      # channel's current one now; nothing for a session that has had no turn on a pod.
      toolkit = Sessions.Toolkit.standing(sessions)
      pods = Fleet.pod_names(Enum.map(sessions, & &1.worker_id))
      # Whether the harness offered each a rerun, when, and what its owner answered.
      asked = Troupe.Plane.Proposals.asked(Enum.map(sessions, & &1.id))

      {:ok,
       sessions
       |> Enum.map(
         &(session_summary(&1)
           |> Map.put(:memory, standing[&1.id])
           |> Map.put(:toolkit, toolkit[&1.id])
           # The pod an active session is on, by name, and `nil` for none: an `active` row
           # on no pod is one the scaler counts and no pod runs.
           |> Map.put(:pod, pods[&1.worker_id])
           |> Map.put(:proposals, Map.get(asked, &1.id, [])))
       )
       |> Names.decorate(owner: :owner_name)}
    end
  end

  @doc """
  Move a session parked because its pod would not run it as its agent to `agent`, one its
  profile offers now under its team's grant, and put it back to sleep, where the next open
  wakes it as that agent; a session pinned to an older version is owed a raise to the one
  that offers it. Audited `session.agent.set` with the administrator, from and to. A write on
  a session, not on a resource a repository holds, so a gitops plane takes it as a direct
  one does.
  """
  @spec sessions_agent_set(actor(), String.t(), String.t()) :: result()
  def sessions_agent_set(actor, session_id, agent) do
    with :ok <- require_admin(actor),
         {:ok, session} <- fetch_session(actor, session_id),
         {:ok, moved} <- AgentMove.move(session, agent, actor.subject, "admin") do
      {:ok, moved |> session_summary() |> Names.decorate(owner: :owner_name)}
    end
  end

  @doc """
  Move every session on `profile` recorded as running as `from` to `to`, among the teams the
  administrator sees: what carries a profile's sessions across a renamed agent. Asleep or
  waiting, a session's row is renamed and its next start runs as `to`; parked for its agent,
  it is put back to sleep as `admin.sessions.agent.set` puts one; running, it is left and
  counted (`running`). One its team's grant does not let run `to` is named in `refused`.
  Each moved session is its own `session.agent.set` audit row.
  """
  @spec sessions_agent_move(actor(), String.t(), String.t(), String.t()) :: result()
  def sessions_agent_move(actor, profile, from, to) do
    with :ok <- require_admin(actor),
         :ok <- profile_named(profile) do
      teams = if actor.role == :platform_admin, do: :all, else: team_ids(actor)
      AgentMove.move_all(profile, from, to, actor.subject, teams)
    end
  end

  defp profile_named(profile) when is_binary(profile) and profile != "", do: :ok

  defp profile_named(_other),
    do: {:error, Error.new(:invalid_params, %{field: "profile", reason: "profile is a profile's name"})}

  # `team` names one, by the rule every team lookup here keeps: another team's name is not
  # found for a team admin. The listing narrows by its id.
  defp team_filter(actor, opts) do
    case Keyword.pop(opts, :team) do
      {nil, opts} ->
        {:ok, opts}

      {name, opts} ->
        with {:ok, team} <- fetch_team(actor, name), do: {:ok, [{:team_id, team.id} | opts]}
    end
  end

  @doc """
  Who has connected a personal credential to which server, and whose identity a session
  carries.

  The console half of person-mode servers, and it exists to make one thing visible that
  people otherwise discover: **a session has one identity.** A person-mode server reaches
  out as the session's *owner*, fixed when the session was activated — so two people
  attached to one session are two actors behind one subject, and the answer to "whose
  credential was that" is the owner's rather than whoever typed.

  What is answered here is deliberately thin, and each absence is the same absence:

  * **whether** somebody has filled a slot, never what is in it. The plane's key manager
    policy has metadata and nothing on the data path, which is the same absence that stops
    it reading a session key.
  * no method removes a slot, because there is no credential here that could be removed.
    An administrator retires the server from the bundle; the credential stays the
    person's.

  `connected` is `false` where the key manager could not be reached, because "we could not
  ask" and "there is nothing there" lead a person to the same next step.
  """
  @spec connections(actor(), String.t() | nil) :: result()
  def connections(actor, team_name \\ nil) do
    with :ok <- require_admin(actor),
         {:ok, team} <- optional_team(actor, team_name) do
      teams = if team, do: [team], else: visible_teams(actor)
      servers = person_servers_by_profile(teams)

      {:ok,
       %{
         servers: Enum.map(servers, &server_connections(&1, teams, naming_triggers(teams))),
         sessions: sessions_carrying(servers, teams),
         # Said in the answer rather than only on the screen, because a model reading this
         # over MCP has to be told the same thing a person is: there is nothing to read.
         credentials_readable: false
       }}
    end
  end

  # Every person-mode server on the profiles these teams are granted, with the profiles it
  # came from. Keyed by name and slot: two profiles carrying the same server is one server
  # somebody connects once.
  defp person_servers_by_profile(teams) do
    for team <- teams,
        grant <- Identity.grants_for_team(team),
        server <- Connections.person_servers(grant.profile),
        reduce: %{} do
      acc ->
        key = {server.name, server.slot}

        existing = Map.get(acc, key, %{name: server.name, slot: server.slot, profiles: []})

        Map.put(acc, key, %{existing | profiles: Enum.uniq([grant.profile | existing.profiles])})
    end
    |> Map.values()
    |> Enum.sort_by(& &1.name)
  end

  # The triggers of these teams that name a connection.
  defp naming_triggers(teams) do
    for team <- teams,
        %{connections: [_ | _]} = trigger <- Triggers.list(team),
        do: {team.name, trigger}
  end

  defp server_connections(server, teams, triggers) do
    people =
      for team <- teams,
          Enum.any?(
            server.profiles,
            &(&1 in Enum.map(Identity.grants_for_team(team), fn g -> g.profile end))
          ),
          user <- Identity.members_of_team(team),
          uniq: true,
          do: user

    server
    |> Map.put(:kind, "value")
    |> Map.put(:triggers, using(triggers, server))
    |> Map.put(
      :people,
      people
      |> Enum.uniq_by(& &1.subject)
      |> Enum.sort_by(& &1.subject)
      |> Enum.map(&person_connection(&1, server.slot))
    )
  end

  defp person_connection(user, slot) do
    {connected, updated_at} =
      case Connections.state(Identity.User.kms_name(user), slot) do
        {:ok, {:present, at}} -> {true, at}
        _absent_or_unasked -> {false, nil}
      end

    %{
      subject: user.subject,
      display_name: user.display_name,
      connected: connected,
      updated_at: updated_at
    }
  end

  # Which triggers name this server on a profile that carries it: how many, and which.
  defp using(triggers, server) do
    names =
      for {team, trigger} <- triggers,
          trigger.profile in server.profiles and server.name in trigger.connections,
          do: "#{team}/#{trigger.name}"

    %{count: length(names), names: Enum.sort(names)}
  end

  # The sessions whose profile carries one of these servers, each with the one identity its
  # calls go out as. Metadata only, like every other session-shaped answer here.
  defp sessions_carrying(servers, teams) do
    profiles = servers |> Enum.flat_map(& &1.profiles) |> MapSet.new()

    by_id = Map.new(teams, &{&1.id, &1.name})

    # Scoped by the team ids even for a platform admin, because the teams here are already
    # the ones this actor may see — and `:platform_admin` would make `for_admin/3` ignore
    # the list, which for a team admin would be every session on the plane.
    for session <- Sessions.for_admin(%{role: :team_admin}, Map.keys(by_id)),
        session.profile in profiles,
        Map.has_key?(by_id, session.team_id) do
      %{
        id: session.id,
        profile: session.profile,
        team: Map.fetch!(by_id, session.team_id),
        # The name every person-mode call goes out as, whoever is driving.
        owner: session.owner_subject,
        state: session.state
      }
    end
    |> Names.decorate(owner: :owner_name)
  end

  @doc """
  What erasing this session will do, before anybody does it.

  The same shape as `team_unlink_preview/3` and for the same reason: the count before the
  deed. Somebody erasing a session is usually right about which session and often wrong
  about what goes with it.

  Three consequences, and the third is the one people get wrong:

  * **the key is destroyed**, every version of it, so no backup of object storage, of
    PostgreSQL or of any volume can recover the content. Erasure here is not a delete of
    rows that a restore would undo.
  * **every object version under the prefix goes**, including prior versions in the
    versioned bucket, which is the place a restore would otherwise find them.
  * **children survive.** A fork is a separate session with its own key, sealed under it
    from the moment it was opened. Erasing a parent leaves every child readable, and the
    number is here because "does this take the forks with it" is the question somebody is
    actually asking and the answer is no.
  """
  @spec session_erase_preview(actor(), String.t()) :: result()
  def session_erase_preview(actor, session_id) do
    with :ok <- require_admin(actor),
         {:ok, session} <- fetch_session(actor, session_id) do
      forks = Sessions.children_of(session.id)

      {:ok,
       %{
         session_id: session.id,
         owner: session.owner_subject,
         profile: session.profile,
         object_bytes: session.object_bytes,
         workspace_bytes: session.workspace_bytes,
         # Named rather than implied, because a console that showed only a count would be
         # asking somebody to trust a number about sessions they cannot see from here.
         survivors: Enum.map(forks, & &1.id),
         survivor_count: length(forks),
         # What the typed confirmation has to match, in the answer rather than assumed by
         # the surface: the MCP tool and the dialog are one rule in two renderings.
         confirm: session.id
       }
       |> Names.decorate(owner: :owner_name)}
    end
  end

  @doc """
  Erase a session, for an administrator entitled to.

  `state` is `erased`, or `erasure_pending` for a session whose key the key manager did not
  destroy; erasing it again tries again (Decisions 756 and 811).
  """
  @spec session_erase(actor(), String.t()) :: result()
  def session_erase(actor, session_id) do
    with :ok <- require_admin(actor),
         {:ok, session} <- fetch_session(actor, session_id) do
      {:ok, _} =
        Audit.record(actor.subject, "session.erase", session_id, %{"profile" => session.profile})

      case Erasure.erase(session, actor: actor.subject, reason: "admin") do
        {:ok, tombstone} ->
          {:ok,
           %{
             session_id: session_id,
             head_hash: tombstone.head_hash,
             state: Sessions.get(session_id).state
           }}

        {:error, reason} ->
          {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
      end
    end
  end

  # -- provisioning -----------------------------------------------------------

  @doc """
  How this plane gets profiles into the cluster, `mode`: `:direct` or `:gitops`; and who
  holds its triggers, `triggers`: `:repository` or `:plane`.

  A panel shows it because the two mean different things. In direct mode the console
  writes a profile; in GitOps mode a repository holds them, the console shows them
  locked, and a write is refused as `managed_by_gitops`. The triggers go with the profiles
  unless the deployment left them to the plane (`gitops_triggers`), and on a direct plane
  they are always the plane's, so a client or an agent knows before it writes one.
  """
  @spec provisioning_mode(actor()) :: result()
  def provisioning_mode(actor) do
    with :ok <- require_admin(actor),
         do: {:ok, %{mode: Provision.mode(), triggers: Gitops.triggers()}}
  end

  @doc """
  Every profile, the cluster policy and every trigger as a repository would hold them:
  what bootstrapping a repository from a running plane commits, before the plane is
  switched to GitOps mode.

  Each is a path and the YAML to put there, with notes where something needs deciding
  first — a profile whose image is `release` is pinned to the image it resolves to. Left
  out of every profile's manifest is what the plane or the cluster writes (`left_out`): a
  repository that held `spec.replicas` would put back its number over the scaler's at
  every apply, and one that held the plane's record of finished drains would undo it. A
  trigger's manifest is its document and nothing else: its key, its runs and its
  revisions stay with the plane (Decision 737).
  """
  @spec profiles_export(actor()) :: result()
  def profiles_export(actor) do
    with :ok <- require_platform_admin(actor), do: {:ok, Gitops.export()}
  end

  @doc """
  What the cluster policy makes of a profile that has not been saved yet.

  The panel's fast feedback, and deliberately the same function admission's check comes
  from: an approximation that disagreed would be worse than no check at all, because a
  person would trust it.
  """
  #
  # A profile that extends another is previewed as it would be in effect. And every profile
  # below the one previewed is too, as this write would leave it, with its diff and the
  # policy's verdict: a change to a parent is seen in each child before it is applied.
  @spec preview(actor(), map()) :: result()
  def preview(actor, attrs) do
    with :ok <- require_platform_admin(actor),
         {:ok, attrs} <- preview_attrs(attrs) do
      name = attrs["name"]
      current = name && Fleet.get_profile(name)

      {:ok,
       %{
         policy: Provision.verdict(attrs),
         changes: Audit.diff(comparable(current), as_written(current, attrs)),
         mode: Provision.mode(),
         extended_by: if(is_binary(name), do: effects_below(name, attrs), else: []),
         capacity: capacity_preview(name, current, attrs),
         problems: preview_problems(attrs)
       }}
    end
  end

  # What resolving the write against its parent has to say, as the effective view says it
  # once saved: a parent's restriction holding over what the write sets, a key not
  # inherited, a server's name clash. None refuses the write.
  defp preview_problems(%{"name" => name, "extends" => parent, "own" => own})
       when is_binary(name) and is_binary(parent) do
    case Extends.resolve(name, %{name => %{extends: parent, written: own}}) do
      {:ok, resolved} -> resolved.problems
      {:error, reason} -> [reason]
    end
  end

  defp preview_problems(_attrs), do: []

  # The ceiling the write leaves against the most its pods could run at once: saved
  # either way, since it is a limit and not a promise, and said so where it is higher.
  defp capacity_preview(name, current, attrs) do
    pick = fn key -> Map.get(attrs, key) || (current && Map.get(current, String.to_existing_atom(key))) end
    max = Map.get(attrs, "max_sessions", current && current.max_sessions)

    at_once =
      Scaler.at_once(%{name: name, provisioner: pick.("provisioner"), size_class: pick.("size_class")})

    %{
      max_sessions: max,
      at_once: at_once_json(at_once),
      above: is_integer(max) and is_integer(at_once.sessions) and max > at_once.sessions
    }
  end

  defp at_once_json(%{sessions: sessions, by: by}),
    do: %{sessions: sessions, by: by && to_string(by)}

  # The write as `profile_put/2` would read it, resolved where it names a parent or stops
  # naming one; a parent the put would refuse is refused here too, with the same sentence.
  defp preview_attrs(attrs) do
    attrs = comparable_attrs(attrs)

    if is_binary(attrs["name"]),
      do: in_effect(Map.take(attrs, @profile_keys)),
      else: {:ok, attrs}
  end

  # The stored profile with the write laid over it, which is what a put leaves: what the
  # write does not send stays as it is, the name included, which a write carries to say
  # which profile and does not change. The write alone against the whole row read the
  # row's every other column as going away.
  defp as_written(current, attrs) do
    sent =
      attrs
      |> comparable_attrs()
      |> Map.take(@profile_keys)
      |> with_channel()
      |> Map.delete("name")

    current
    |> comparable()
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.merge(sent)
  end

  # -- the platform's own settings --------------------------------------------

  @doc """
  Every platform setting: its value, where that value came from, and what changing it does.

  A team admin may read this. The values here are not secrets — the one thing that would
  be, a credential, is reported as set or not and never returned — and a team admin who
  can see that the platform admin group is a group they are not in has been told something
  true and useful rather than something they could exploit.

  The panels come back with the settings rather than being the console's own list, so the
  console does not hold an opinion about how the platform's configuration is arranged and
  a setting added to `Troupe.Plane.Settings` appears on the page with nothing else changed.
  """
  @spec settings_list(actor()) :: result()
  def settings_list(actor) do
    with :ok <- require_admin(actor) do
      # The plane's model's group says, beside its sentence, whether the deployment set a
      # key and what an ask still lacks: the key is never a setting, so no row could.
      groups =
        Enum.map(Settings.groups(), fn
          {:assistant = key, title, blurb} ->
            %{key: key, title: title, blurb: blurb, note: Assistant.note()}

          {key, title, blurb} ->
            %{key: key, title: title, blurb: blurb}
        end)

      {:ok,
       %{
         groups: groups,
         settings: Settings.all(),
         ladder: Ladder.rungs(),
         # Which of them more than one rung decides, so a surface can put the chip on the
         # right fields without asking about every setting it has. A console is an API
         # client here like any other and cannot read the resolver to find out.
         laddered: Ladder.laddered() |> Map.keys() |> Enum.sort()
       }}
    end
  end

  @doc """
  For one setting, the value in force, the rung that decided it, and every rung that had
  an opinion.

  The thing that makes a ladder usable rather than merely correct. An administrator
  looking at a retention of thirty days where they set three hundred and sixty-five needs
  to know *who* said thirty — and a view that answered only the winner would leave them
  to guess between the deployment, the platform and their own team.

  `team` is optional: without it the answer is the two rungs above every team, which is
  what a platform admin asks when they want to know what a team may not exceed.
  """
  @spec setting_effective(actor(), String.t(), String.t() | nil) :: result()
  def setting_effective(actor, key, team_name) do
    with :ok <- require_admin(actor),
         {:ok, team} <- optional_team(actor, team_name) do
      case Ladder.effective(key, team) do
        nil ->
          {:error,
           Error.new(:not_found, %{
             setting: key,
             reason: "not a setting more than one rung decides",
             laddered: Ladder.laddered() |> Map.keys() |> Enum.sort()
           })}

        resolved ->
          {:ok, Map.put(resolved, :team, team && team.name)}
      end
    end
  end

  @doc """
  Change one setting.

  Audited like any other change, and with the same diff shape, so a setting that locked
  everybody out is answerable in the audit log rather than being a mystery about the
  deployment.
  """
  @spec setting_put(actor(), String.t(), String.t()) :: result()
  def setting_put(actor, key, value) do
    with :ok <- require_platform_admin(actor),
         :ok <- published_there(key, value) do
      before = Settings.get(key)
      organisation = Settings.organisation_channel()

      case Settings.put(key, value, actor.subject) do
        {:ok, applied} ->
          changes = Audit.diff(%{key => before}, %{key => applied.value})
          {:ok, _} = Audit.record(actor.subject, setting_put_kind(value), key, changes)
          {:ok, applied |> Map.put(:changes, changes) |> composed_again(key, organisation, actor)}

        {:error, reason} ->
          {:error, setting_error(key, reason)}
      end
    end
  end

  @doc "Put a setting back to whatever this plane was deployed with."
  @spec setting_reset(actor(), String.t()) :: result()
  def setting_reset(actor, key) do
    with :ok <- require_platform_admin(actor) do
      before = Settings.get(key)
      organisation = Settings.organisation_channel()

      case Settings.reset(key, actor.subject) do
        {:ok, applied} ->
          changes = Audit.diff(%{key => before}, %{key => applied.value})
          {:ok, _} = Audit.record(actor.subject, "setting.reset", key, changes)
          {:ok, applied |> Map.put(:changes, changes) |> composed_again(key, organisation, actor)}

        {:error, reason} ->
          {:error, setting_error(key, reason)}
      end
    end
  end

  # A channel with nothing published on it would give every profile nothing, so it is named
  # only once there is something there.
  defp published_there("organisation_channel" = key, value) when is_binary(value) do
    channel = String.trim(value)

    if channel == "" or Bundles.Effective.reserved?(channel) or Bundles.current(channel) != nil do
      :ok
    else
      {:error,
       Error.new(:invalid_params, %{
         setting: key,
         reason: "nothing is published on #{channel}: publish it, then name it here"
       })}
    end
  end

  defp published_there(_key, _value), do: :ok

  # What lies under every profile's toolkit changed: each is composed again before the
  # call answers.
  defp composed_again(answer, "organisation_channel", before, actor) do
    if Settings.organisation_channel() == before,
      do: answer,
      else: Map.put(answer, :profiles, Bundles.refresh_all(actor))
  end

  defp composed_again(answer, _key, _before, _actor), do: answer

  # An empty value is a reset (`Settings.put/3`), and the audit log says what happened.
  defp setting_put_kind(value),
    do: if(Settings.resets?(value), do: "setting.reset", else: "setting.put")

  defp setting_error(key, :unknown_setting),
    do: Error.new(:not_found, %{setting: key})

  defp setting_error(key, :not_editable),
    do:
      Error.new(:invalid_params, %{
        setting: key,
        reason: "this one belongs to the deployment and cannot be changed from here"
      })

  defp setting_error(key, {:invalid, why}),
    do: Error.new(:invalid_params, %{setting: key, reason: why})

  @doc """
  Test the identity configuration, and optionally a group before making it the admin one.

  Four checks with what each proved, because the design asks for a check list rather than a
  tick: an operator whose sign-in is broken needs to know *which* of the four things is
  wrong, and they are separable. Three are about the provider and come from `OIDC`; the
  fourth is about this plane and is the one that actually decides whether anybody can
  administer anything.

  `group` is what makes this a check rather than a report. The way to lock every
  administrator out of a platform is to save a `platform_admin_group` that nobody is in,
  and the way to not do that is to be told, before saving, how many people would be
  administrators afterwards and whether you are one of them. So the console asks with the
  value in the field, not the value in the database.
  """
  @spec identity_check(actor(), String.t() | nil) :: result()
  def identity_check(actor, group \\ nil) do
    with :ok <- require_admin(actor) do
      candidate = presence(group) || Settings.get("platform_admin_group")
      checks = OIDC.check() ++ [admin_group_check(actor, candidate)]

      {:ok,
       %{
         checks: checks,
         ok: Enum.all?(checks, & &1.ok),
         group: candidate,
         # Not a check, because nothing here can prove it: the provider is the only thing
         # that knows which redirect URIs are registered. Reported so it can be compared
         # against the registration by eye, which is the actual repair.
         redirect_uri: redirect_uri()
       }}
    end
  end

  # Nothing here talks to the provider. It asks this plane's own tables who has arrived
  # carrying the group, which is the thing that decides who is an administrator — a group
  # that exists in Entra and has never appeared in a token grants nobody anything here.
  defp admin_group_check(_actor, nil) do
    OIDC.check_result(
      "Platform admins",
      false,
      "No platform admin group is set, so nobody who signs in is a platform admin.",
      0
    )
  end

  defp admin_group_check(actor, candidate) do
    claim = Settings.get("groups_claim")

    case Identity.get_group(candidate) do
      nil ->
        OIDC.check_result(
          "Platform admins",
          false,
          "#{candidate} has never arrived in the #{claim} claim of anybody's token. Either the group id is wrong, or the provider is not sending group claims, or nobody in it has signed in yet.",
          0
        )

      group ->
        members = Identity.members_of(group)
        you = Enum.any?(members, &(&1.subject == actor.subject))

        OIDC.check_result(
          "Platform admins",
          members != [],
          "#{people(length(members))} known here #{if length(members) == 1, do: "carries", else: "carry"} #{candidate} in the #{claim} claim" <>
            if(you, do: ", including you.", else: ", and you are not one of them."),
          0
        )
    end
  end

  defp people(1), do: "1 person"
  defp people(n), do: "#{n} people"

  defp presence(nil), do: nil
  defp presence(""), do: nil
  defp presence(value), do: value

  # The redirect URI the provider has to have registered is the console's own address: it
  # signs in as a public client from its page, and the code comes back to where the page
  # is. The plane redeems nothing itself any more, so a plane without a console has no
  # redirect to register.
  defp redirect_uri do
    with console when console != "" <-
           Application.get_env(:troupe_plane, :console_url, "/console"),
         url when is_binary(url) <- Artifacts.console_url() do
      String.trim_trailing(url, "/")
    else
      _none -> nil
    end
  end

  # -- which client versions this plane serves -------------------------------

  @doc """
  Every component's version policy: the recommended version, the minimum, the blocked list,
  and who set them last (Decision 868).

  Readable by a team admin, because "why is my team's terminal refused" is their question;
  changing it is a platform admin's, since it holds every team's clients alike.

  Beside it the fleet (#657): per component, how many clients last seen are current,
  behind the recommended version, or refused at their next `initialize`, and who they are
  with the version each last ran and since when. A team admin's is their teams' people.
  """
  @spec clients_get(actor()) :: result()
  def clients_get(actor) do
    with :ok <- require_admin(actor) do
      {:ok, %{clients: ClientVersions.all(), fleet: ClientsSeen.fleet(people_seen_by(actor))}}
    end
  end

  defp people_seen_by(%{role: :platform_admin}), do: :all

  defp people_seen_by(actor) do
    actor
    |> visible_teams()
    |> Enum.flat_map(&Identity.members_of_team/1)
    |> Enum.map(& &1.id)
    |> Enum.uniq()
  end

  @doc """
  Change one component's version policy.

  Partial: the keys sent change, a key sent as `null` is cleared, and `blocked` is the whole
  list. Refused, with nothing written, for a version SemVer cannot read, a minimum newer
  than the recommended version, or a recommended version that is blocked. Audited with the
  diff, and with how many of the component's clients last seen the policy now finds
  current, behind and refused (`affected`). A client is held to it at its next `initialize`.

  `dry_run: true` makes every check and answers the same, the policy as the put would
  leave it with its `changes` and `affected`, and writes and audits nothing, so a preview
  says what the plane would do rather than what a console works out (`dry_run: true` is in
  the answer).
  """
  @spec clients_put(actor(), String.t(), map(), boolean() | nil) :: result()
  def clients_put(actor, component, policy, dry_run \\ false) do
    dry_run = dry_run == true

    with :ok <- require_platform_admin(actor) do
      case ClientVersions.put(component, policy || %{}, actor.subject, dry_run: dry_run) do
        {:ok, %{before: before, now: now}} ->
          changes = Audit.diff(policy_fields(before), policy_fields(now))
          affected = ClientsSeen.affected(component, policy_fields(now))
          detail = Map.put(changes, "affected", affected)
          :ok = audit_put(dry_run, actor, component, detail)

          {:ok,
           now
           |> Map.put(:changes, changes)
           |> Map.put(:affected, affected)
           |> Map.put(:dry_run, dry_run)}

        {:error, why} ->
          {:error, Error.new(:invalid_params, why)}
      end
    end
  end

  # A dry run is audited nowhere: nothing was changed.
  defp audit_put(true, _actor, _component, _detail), do: :ok

  defp audit_put(false, actor, component, detail) do
    {:ok, _} = Audit.record(actor.subject, "clients.put", component, detail)
    :ok
  end

  @doc "The keys a component's policy takes, as `admin.clients.put` declares them."
  @spec client_policy_keys() :: [String.t()]
  def client_policy_keys, do: ClientVersions.keys()

  defp policy_fields(policy), do: Map.take(policy, [:recommended, :minimum, :blocked])

  # -- the plane's own signing key --------------------------------------------

  @doc """
  The key this plane signs what it tells people's machines with (`Signing`): its public
  half, fingerprint and when it was made, and every version's. Made on first use.

  Readable by a team admin, whose people are asked to check the fingerprint; rotated only
  by a platform admin, since every machine signed in to the plane is then asked to accept
  the new one.
  """
  @spec signing_get(actor()) :: result()
  def signing_get(actor) do
    with :ok <- require_admin(actor), do: signing_key(Signing.key())
  end

  @doc """
  A new version of the signing key, which signs from then on. Every machine that pinned the
  old one refuses what the new one signs until its person accepts it, with its fingerprint
  shown, so it is confirmed by the current key's fingerprint, typed back. Audited with the
  fingerprints and versions, before and after.
  """
  @spec signing_rotate(actor(), String.t() | nil) :: result()
  def signing_rotate(actor, fingerprint) do
    with :ok <- require_platform_admin(actor),
         {:ok, current} <- signing_key(Signing.key()),
         :ok <- confirm_fingerprint(current, fingerprint),
         {:ok, %{before: before, now: now}} <- signing_key(Signing.rotate()) do
      changes = Audit.diff(signing_fields(before), signing_fields(now))
      {:ok, _} = Audit.record(actor.subject, "signing.rotate", Signing.name(), changes)
      {:ok, Map.put(now, "changes", changes)}
    end
  end

  # -- releases kept on the plane --------------------------------------------

  # -- platform news ----------------------------------------------------------

  @doc """
  Every message written for the organisation (`News`): those showing first, then the
  scheduled, then the retired, each with its state, its window, who wrote and last changed
  it, and how many people dismissed it. A platform admin's, as the writing is.
  """
  @spec news_list(actor()) :: result()
  def news_list(actor) do
    with :ok <- require_platform_admin(actor) do
      {:ok, %{"news" => News.list(), "tones" => News.tones()}}
    end
  end

  @doc """
  Write a message for everybody in the organisation, or change one. With no `id` it is
  made from `attrs`, which needs a title; with one, only the keys `attrs` holds change.
  It reaches every open client at once, and is audited as `news.put` with what changed and
  the body's size, never its text. Not configuration: it is written the same way on a
  plane whose profiles a repository holds.
  """
  @spec news_put(actor(), String.t() | nil, map()) :: result()
  def news_put(actor, id, attrs) do
    with :ok <- require_platform_admin(actor),
         {:ok, {message, before}} <- News.put(actor.subject, id, attrs) do
      changes = Audit.diff(news_audited(before), news_audited(message))
      {:ok, _} = Audit.record(actor.subject, "news.put", message.id, changes)
      {:ok, %{"news" => News.row(message), "created" => is_nil(before), "changes" => changes}}
    end
  end

  @doc """
  Retire a message now: nobody is shown it from here on, whether it was showing or still
  scheduled. Audited as `news.retire`. Undone by `news_put/3` with a later `retire_at`, or
  none.
  """
  @spec news_retire(actor(), String.t()) :: result()
  def news_retire(actor, id) do
    with :ok <- require_platform_admin(actor),
         {:ok, {message, before}} <- News.retire(actor.subject, id) do
      changes = Audit.diff(news_audited(before), news_audited(message))
      {:ok, _} = Audit.record(actor.subject, "news.retire", message.id, changes)
      {:ok, %{"news" => News.row(message), "changes" => changes}}
    end
  end

  # What the audit trail keeps of a message: its title, tone and window, and how long its
  # body is. The text is on the message.
  defp news_audited(nil), do: %{}

  defp news_audited(message) do
    %{
      "title" => message.title,
      "tone" => message.tone,
      "show_from" => DateTime.to_iso8601(message.show_from),
      "retire_at" => message.retire_at && DateTime.to_iso8601(message.retire_at),
      "body_bytes" => byte_size(message.body)
    }
  end

  # -- feedback ---------------------------------------------------------------

  @doc """
  The feedback people sent (`Feedback`): a team admin their teams', a platform admin every
  row, new first, then newest first, narrowed by `team`, `kind` and `state`, each nil for
  any. Each row carries the person's words and the facts their client filled in.
  """
  @spec feedback_list(actor(), String.t() | nil, String.t() | nil, String.t() | nil) :: result()
  def feedback_list(actor, team, kind, state) do
    filters = %{"team" => team, "kind" => kind, "state" => state}

    with :ok <- require_admin(actor),
         {:ok, rows} <- Feedback.list(feedback_scope(actor), filters) do
      {:ok,
       %{
         "feedback" => rows,
         "kinds" => Feedback.kinds(),
         "states" => Feedback.states(),
         "teams" => Enum.map(visible_teams(actor), & &1.name)
       }}
    end
  end

  @doc "One row of feedback, as the list has it; `not_found` for a row of another team."
  @spec feedback_get(actor(), String.t()) :: result()
  def feedback_get(actor, id) do
    with :ok <- require_admin(actor),
         {:ok, entry} <- Feedback.fetch(feedback_scope(actor), id) do
      {:ok, %{"feedback" => Feedback.row(entry)}}
    end
  end

  @doc """
  Mark a row `read` or `closed`. Audited as `feedback.read` or `feedback.closed`; a row
  closed tells the person who sent it. A row already so is answered as it is, unaudited.
  """
  @spec feedback_mark(actor(), String.t(), String.t()) :: result()
  def feedback_mark(actor, id, state) do
    with :ok <- require_admin(actor),
         {:ok, entry} <- Feedback.fetch(feedback_scope(actor), id),
         {:ok, {marked, before}} <- Feedback.mark(entry, state, actor.subject) do
      feedback_answer(actor, marked, before)
    end
  end

  @doc """
  A row raised: the administrator opened an issue for it themselves and pastes its address
  back. Audited as `feedback.raised` with the address; the person who sent it is told,
  with the address. The plane opened nothing and sent nothing to GitHub.
  """
  @spec feedback_raised(actor(), String.t(), String.t()) :: result()
  def feedback_raised(actor, id, issue_url) do
    with :ok <- require_admin(actor),
         {:ok, entry} <- Feedback.fetch(feedback_scope(actor), id),
         {:ok, {marked, before}} <- Feedback.mark(entry, "raised", actor.subject, issue_url) do
      feedback_answer(actor, marked, before)
    end
  end

  defp feedback_scope(%{role: :platform_admin}), do: :all
  defp feedback_scope(actor), do: actor.teams

  # The audit keeps where the row went and the issue's address, never the person's words.
  defp feedback_answer(_actor, entry, entry),
    do: {:ok, %{"feedback" => Feedback.row(entry), "changes" => %{}}}

  defp feedback_answer(actor, entry, before) do
    changes =
      Audit.diff(
        %{"state" => before.state, "issue_url" => before.issue_url},
        %{"state" => entry.state, "issue_url" => entry.issue_url}
      )

    {:ok, _} =
      Audit.record(
        actor.subject,
        "feedback.#{entry.state}",
        entry.id,
        Map.put(changes, "kind", entry.kind)
      )

    {:ok, %{"feedback" => Feedback.row(entry), "changes" => changes}}
  end

  @doc """
  The releases kept in the plane's object store for `/downloads` (`Releases`): each version
  mirrored, newest first, with how many files it holds, those a copy is under way for, and
  where releases are fetched from and handed out. Readable by either admin, whose people
  update from them.
  """
  @spec releases_list(actor()) :: result()
  def releases_list(actor) do
    with :ok <- require_admin(actor) do
      case Releases.list() do
        {:ok, releases} ->
          {:ok,
           %{
             "releases" => releases,
             "source" => Releases.source(),
             "release_url" => ClientVersions.release_url()
           }}

        {:error, reason} ->
          {:error, Error.new(:unavailable, %{reason: reason})}
      end
    end
  end

  @doc """
  Mirror a release into the plane's object store, from where releases are published: its
  manifest is checked against the release keys first, and one they did not sign, or one
  naming another version, is refused with nothing copied. The files are then copied in the
  background, each held to the manifest; the release counts as mirrored once its manifest
  is written, last. Audited as `release.mirror`, and its outcome as `release.mirrored` or
  `release.mirror_failed`. A platform admin's: it is what every machine updating from the
  plane installs.
  """
  @spec releases_mirror(actor(), String.t() | nil) :: result()
  def releases_mirror(actor, version) do
    with :ok <- require_platform_admin(actor),
         {:ok, version} <- release_version(version),
         {:ok, manifest} <-
           mirror_started(Releases.start(version, then: &mirrored(actor.subject, version, &1))) do
      files = length(manifest.artifacts)
      {:ok, _} = Audit.record(actor.subject, "release.mirror", "v#{version}", %{"files" => files})
      {:ok, %{"version" => version, "state" => "mirroring", "files" => files}}
    end
  end

  # The copy's outcome, which ends after `releases_mirror/2` has answered.
  defp mirrored(subject, version, {:ok, copied}),
    do:
      Audit.record(subject, "release.mirrored", "v#{version}", %{
        "files" => copied.files,
        "bytes" => copied.bytes
      })

  defp mirrored(subject, version, {:error, why}) do
    Logger.warning("troupe plane: release #{version} was not mirrored: #{why}")
    Audit.record(subject, "release.mirror_failed", "v#{version}", %{"reason" => why})
  end

  defp release_version(version) when is_binary(version) and version != "",
    do: {:ok, version |> String.trim() |> String.trim_leading("v")}

  defp release_version(_version),
    do: {:error, Error.new(:invalid_params, %{field: "version", reason: "a release's version, as 0.24.0-beta"})}

  defp mirror_started({:ok, manifest}), do: {:ok, manifest}

  defp mirror_started({:error, why}),
    do: {:error, Error.new(:invalid_params, %{reason: why})}

  defp signing_key({:ok, key}), do: {:ok, key}

  defp signing_key({:error, reason}),
    do:
      {:error,
       Error.new(:unavailable, %{
         reason:
           "OpenBao's transit engine did not answer for the plane's signing key: " <>
             inspect(reason)
       })}

  defp confirm_fingerprint(%{"fingerprint" => fingerprint}, fingerprint), do: :ok

  defp confirm_fingerprint(%{"fingerprint" => expected}, _given) do
    {:error,
     Error.new(:invalid_params, %{
       reason: "the fingerprint to confirm with is the current key's, #{expected}",
       fingerprint: expected
     })}
  end

  defp signing_fields(key), do: %{fingerprint: key["fingerprint"], version: key["version"]}

  # -- the organisation's memory ----------------------------------------------

  @doc """
  Every memory document the actor may read (`Troupe.Plane.Memory`): the organisation's,
  each team's they administer (every team's for a platform admin), and for a platform
  admin each worker profile's; each with its version in force, who saved it and when, and
  whether the actor may change it. With the limit a document is held to.

  A team admin reads the organisation's and changes only their teams'; the organisation's
  and the profiles' are a platform admin's to change.
  """
  @spec memory_list(actor()) :: result()
  def memory_list(actor) do
    with :ok <- require_admin(actor) do
      platform? = actor.role == :platform_admin

      profiles =
        if platform?,
          do: Enum.map(Fleet.list_profiles(), &memory_row(&1.name, "profile", &1.name, true)),
          else: []

      {:ok,
       %{
         limit: Troupe.Protocol.Memory.max_bytes(),
         organisation: memory_row(:organisation, "organisation", nil, platform?),
         teams: Enum.map(visible_teams(actor), &memory_row(&1, "team", &1.name, true)),
         profiles: profiles
       }}
    end
  end

  defp memory_row(owner, scope, name, editable?) do
    %{
      scope: scope,
      name: name,
      subject: Memory.subject(owner),
      editable: editable?,
      current: owner |> Memory.current() |> then(&(&1 && Memory.summary(&1)))
    }
  end

  @doc """
  One memory document: a version's text (the one in force where none is named), every
  version with who saved it and when, and what the version shown changed against the one
  before it, line by line. `scope` is `organisation`, `team` or `profile`; `name` the
  team's or the profile's. A profile's has `inherited` besides: the documents of the
  profiles it extends, which its sessions read before its own, the one that extends nothing
  first, each with the profile it is from and the version in force.

  `against` names another version to compare the one shown with, in place of the one
  before it: what the editor's side-by-side shows. And `readers`: the running sessions the
  document reaches that have had a turn, each with the version of it that turn ran under and
  whether that is behind the version in force (`Memory.readers/1`). And `lines`: each line of
  the version shown with who wrote it, the version it came in and, for an agent's entry, the
  session and the agent (`Memory.blame/2`).
  """
  @spec memory_get(actor(), String.t(), String.t() | nil, integer() | nil, integer() | nil) ::
          result()
  def memory_get(actor, scope, name, version, against \\ nil) do
    with {:ok, owner, editable?} <- memory_owner(actor, scope, name),
         {:ok, shown} <- memory_version(owner, version),
         {:ok, before} <- memory_against(owner, shown, against) do
      {:ok,
       %{
         scope: scope,
         name: memory_name(owner),
         subject: Memory.subject(owner),
         limit: Troupe.Protocol.Memory.max_bytes(),
         editable: editable?,
         version: shown && shown.version,
         text: (shown && shown.text) || "",
         shown: shown && Memory.summary(shown),
         against: before && before.version,
         against_text: before && before.text,
         diff: Memory.diff(before && before.text, shown && shown.text),
         versions: owner |> Memory.versions() |> Enum.map(&Memory.summary/1),
         lines: memory_lines(owner, shown),
         entries: memory_entries(owner, shown),
         inherited: memory_inherited(scope, owner),
         readers: memory_readers(owner)
       }}
    end
  end

  @doc """
  Every person who keeps a memory document of their own, for a platform admin: each with
  their subject and name and the version in force (who saved it, when, its size), never its
  text. Reading one is `memory_person/4`.
  """
  @spec memory_people(actor()) :: result()
  def memory_people(actor) do
    with :ok <- require_platform_admin(actor) do
      people =
        Enum.map(Memory.people(), fn {user, document} ->
          %{
            subject: user.subject,
            name: user.display_name,
            document: Memory.subject(user),
            current: Memory.summary(document)
          }
        end)

      {:ok, %{limit: Troupe.Protocol.Memory.max_bytes(), people: people}}
    end
  end

  @doc """
  A person's own memory document as a platform admin reads it: a version's text, every
  version, its change against the one before (or `against`), who wrote each line and its
  entries, as `memory_get/5` answers the organisation's. Read only: a person's own is
  changed by them and their agents alone, and goes when the person is removed. Every read
  is audited as `memory.read` on `user/<subject>`, naming the version read, so the person's
  administrators can be asked who read whose.
  """
  @spec memory_person(actor(), String.t(), integer() | nil, integer() | nil) :: result()
  def memory_person(actor, subject, version, against \\ nil) do
    with :ok <- require_platform_admin(actor),
         {:ok, person} <- memory_person_of(subject),
         {:ok, shown} <- memory_version(person, version),
         {:ok, before} <- memory_against(person, shown, against) do
      {:ok, _} =
        Audit.record(actor.subject, "memory.read", Memory.subject(person), %{
          "person" => person.subject,
          "version" => if(shown, do: shown.version, else: 0)
        })

      {:ok, person_memory(person, shown, before)}
    end
  end

  # A person's own as `memory_person/4` answers it: as `memory_get/5`'s, never editable.
  defp person_memory(person, shown, before) do
    %{
      scope: "person",
      name: person.subject,
      person: %{subject: person.subject, name: person.display_name},
      subject: Memory.subject(person),
      limit: Troupe.Protocol.Memory.max_bytes(),
      editable: false,
      version: shown && shown.version,
      text: (shown && shown.text) || "",
      shown: shown && Memory.summary(shown),
      against: before && before.version,
      against_text: before && before.text,
      diff: Memory.diff(before && before.text, shown && shown.text),
      versions: person |> Memory.versions() |> Enum.map(&Memory.summary/1),
      lines: memory_lines(person, shown),
      entries: memory_entries(person, shown)
    }
  end

  defp memory_person_of(subject) when is_binary(subject) do
    case Identity.get_user(subject) do
      %Identity.User{kind: "user", id: id} = user when is_binary(id) -> {:ok, user}
      _none -> {:error, Error.new(:not_found, %{person: subject})}
    end
  end

  defp memory_person_of(_subject),
    do: {:error, Error.new(:invalid_params, %{field: "person", reason: "person is a person's subject"})}

  # Who wrote each line of the version shown, and from which session; nothing for none.
  defp memory_lines(_owner, nil), do: []
  defp memory_lines(owner, shown), do: Memory.blame(owner, shown.version)

  # The version shown as its `## Topic` sections, each with who last changed it.
  defp memory_entries(_owner, nil), do: []
  defp memory_entries(owner, shown), do: Memory.InEffect.entries(owner, shown.version)

  # The version a version is compared with: the one named, or the one before it.
  defp memory_against(owner, shown, nil),
    do: {:ok, if(shown && shown.version > 1, do: Memory.version(owner, shown.version - 1))}

  defp memory_against(owner, _shown, number), do: memory_version(owner, number)

  defp memory_readers(owner) do
    readers = Memory.readers(owner)

    sessions =
      readers.sessions
      |> Enum.map(fn row -> Map.update!(row, :turn_at, &(&1 && DateTime.to_iso8601(&1))) end)
      |> Names.decorate(owner: :owner_name)

    %{readers | sessions: sessions}
  end

  # What a profile's sessions read before its own: the documents of the profiles it
  # extends, the one that extends nothing first, each with where it came from.
  defp memory_inherited("profile", profile) do
    profile
    |> Memory.inherited()
    |> Enum.map(fn {parent, document} ->
      document |> Memory.summary() |> Map.merge(%{"profile" => parent, "text" => document.text})
    end)
  end

  defp memory_inherited(_scope, _owner), do: []

  defp memory_version(owner, nil), do: {:ok, Memory.current(owner)}

  defp memory_version(owner, number) when is_integer(number) do
    case Memory.version(owner, number) do
      nil -> {:error, Error.new(:not_found, %{version: number})}
      found -> {:ok, found}
    end
  end

  defp memory_version(_owner, _other),
    do: {:error, Error.new(:invalid_params, %{reason: "version is a number"})}

  @doc """
  What saving `text` as a memory document would do, written nowhere: the lines it changes
  against the version in force, its size against the limit, and which sessions read it and
  when. Refused, as the save would be, for a text past the limit or for an actor who may
  not change the document.
  """
  @spec memory_preview(actor(), String.t(), String.t() | nil, String.t() | nil, list() | nil) :: result()
  def memory_preview(actor, scope, name, text, entries \\ nil) do
    with {:ok, owner} <- memory_writer(actor, scope, name),
         {:ok, text} <- memory_text(text, entries) do
      current = Memory.current(owner)
      text = Troupe.Protocol.Memory.normalise(text)

      {:ok,
       %{
         subject: Memory.subject(owner),
         version: current && current.version,
         bytes: byte_size(text),
         limit: Troupe.Protocol.Memory.max_bytes(),
         unchanged: (current && current.text) == text or (is_nil(current) and text == ""),
         diff: Memory.diff(current && current.text, text),
         effect: memory_effect(owner),
         readers: memory_readers(owner)
       }}
    end
  end

  @doc """
  Roll a memory document back to version `to`: a save of that version's text as the next
  version, over `version` as any save is, so the history keeps every version and the audit's
  `memory.put` says `rolled back to v<to>`. The text in force already makes no version.
  """
  @spec memory_rollback(actor(), String.t(), String.t() | nil, integer() | nil, integer() | nil) ::
          result()
  def memory_rollback(actor, scope, name, to, version) do
    with {:ok, owner} <- memory_writer(actor, scope, name),
         {:ok, %{text: text}} <- memory_rollback_to(owner, to) do
      memory_save(actor, owner, text, version, %{"rolled_back_to" => to, "note" => "rolled back to v#{to}"})
    end
  end

  defp memory_rollback_to(owner, to) when is_integer(to), do: memory_version(owner, to)

  defp memory_rollback_to(_owner, _to),
    do: {:error, Error.new(:invalid_params, %{field: "to", reason: "to is the number of the version to roll back to"})}

  @doc """
  Tell one running session a memory document reaches what it reads now, again: on a pod,
  `session.memory`, which it reads at its next turn (a pod's session also asks as every turn
  begins, so this is for an administrator who will not wait for one). A session on a person's
  machine is not told; its daemon asks at its next poll, and the answer says so. Written
  nowhere and not audited: it changes nothing but when a session hears.
  """
  @spec memory_nudge(actor(), String.t(), String.t() | nil, String.t() | nil) :: result()
  def memory_nudge(actor, scope, name, session_id) do
    with {:ok, owner} <- memory_writer(actor, scope, name) do
      case is_binary(session_id) && Memory.nudge(owner, session_id) do
        {:ok, told} -> {:ok, told}
        _not_reached -> {:error, Error.new(:not_found, %{session_id: session_id, reason: "no running session this document reaches"})}
      end
    end
  end

  @doc """
  Save `text` as the next version of a memory document, over `version`, the version the
  editor started from (`0` for a document never saved): somebody else's save since is
  refused as a conflict, naming the version now in force. A text the same as the one in
  force makes no version. Audited as `memory.put` with the version, size and hash, before
  and after; every version's text is kept, so the audit names the versions to compare.
  """
  @spec memory_put(actor(), String.t(), String.t() | nil, String.t() | nil, integer() | nil, list() | nil) ::
          result()
  def memory_put(actor, scope, name, text, version, entries \\ nil) do
    with {:ok, owner} <- memory_writer(actor, scope, name),
         {:ok, text} <- memory_text(text, entries) do
      memory_save(actor, owner, text, version, %{})
    end
  end

  # One save, as a put or a rollback makes it; `note` is what the audit row says besides
  # the version, size and hash.
  defp memory_save(actor, owner, text, version, note) do
    case Memory.put(owner, text, actor.subject, version) do
      {:ok, :unchanged} ->
        current = Memory.current(owner)
        {:ok, %{document: current && Memory.summary(current), changes: %{}}}

      {:ok, %{before: before, now: now}} ->
        changes = Audit.diff(memory_fields(before), memory_fields(now))
        {:ok, _} = Audit.record(actor.subject, "memory.put", Memory.subject(owner), Map.merge(changes, note))
        # The sessions running now read it from their next turn.
        _told = Memory.announce(owner)
        {:ok, %{document: Memory.summary(now), changes: changes}}

      {:error, {:conflict, current}} ->
        {:error,
         Error.new(:conflict, %{
           reason:
             "#{Memory.subject(owner)} was saved by somebody else since version #{version}; " <>
               "version #{current} is in force now",
           version: current
         })}

      {:error, reason} ->
        {:error, Error.new(:invalid_params, %{reason: reason})}
    end
  end

  defp memory_fields(nil), do: %{version: 0, bytes: 0, hash: nil}

  defp memory_fields(document),
    do: %{version: document.version, bytes: byte_size(document.text), hash: document.hash}

  # A save's document: `text` as written, or `entries` written as `## Topic` sections in
  # their order, each heading as given (`Entries.render/1`).
  defp memory_text(nil, entries) when not is_nil(entries) do
    case Entries.cast(entries) do
      {:ok, entries} -> memory_text(Entries.render(entries), nil)
      {:error, reason} -> {:error, Error.new(:invalid_params, %{field: "entries", reason: reason})}
    end
  end

  defp memory_text(nil, nil), do: {:error, Error.new(:invalid_params, %{missing: "text", reason: "give the document as text or as entries"})}

  defp memory_text(text, _entries) do
    case Troupe.Protocol.Memory.check(text) do
      :ok -> {:ok, text}
      {:error, reason} -> {:error, Error.new(:invalid_params, %{field: "text", reason: reason})}
    end
  end

  # Which document, and whether the actor may change it: the organisation's is readable by
  # any admin and a platform admin's to change; a team's is its admins' (and a platform
  # admin's), found as `fetch_team/2` finds a team, so another team's admin is told it does
  # not exist; a profile's is a platform admin's, as the profile is.
  defp memory_owner(actor, "organisation", _name) do
    with :ok <- require_admin(actor), do: {:ok, :organisation, actor.role == :platform_admin}
  end

  defp memory_owner(actor, "team", name) do
    with {:ok, team} <- fetch_team(actor, name), do: {:ok, team, true}
  end

  defp memory_owner(actor, "profile", name) do
    with :ok <- require_platform_admin(actor) do
      if Memory.profile?(name),
        do: {:ok, name, true},
        else: {:error, Error.new(:not_found, %{profile: name})}
    end
  end

  defp memory_owner(_actor, scope, _name) do
    {:error,
     Error.new(:invalid_params, %{
       field: "scope",
       reason:
         "scope is one of #{Enum.join(Troupe.Protocol.Memory.organisation_scopes(), ", ")}: " <>
           "a person's own memory is read with admin.memory.person, and changed by them alone",
       scope: scope
     })}
  end

  # A refusal says, in words, who may change the document, since a person's own app asks
  # this as them and shows them the plane's sentence.
  defp memory_writer(actor, scope, name) do
    case memory_owner(actor, scope, name) do
      {:ok, owner, true} -> {:ok, owner}
      {:ok, _owner, false} -> actor |> require_platform_admin() |> memory_refusal(scope, name)
      error -> memory_refusal(error, scope, name)
    end
  end

  defp memory_refusal({:error, %Error{message: token, data: data} = error}, scope, name)
       when is_map(data) and not is_map_key(data, :reason) and
              (token == "forbidden" or (token == "not_found" and scope == "team")) do
    {:error, %{error | data: Map.put(data, :reason, memory_who(token, scope, name))}}
  end

  defp memory_refusal(other, _scope, _name), do: other

  defp memory_who(_token, "organisation", _name),
    do: "only a platform administrator changes the organisation's memory"

  defp memory_who("not_found", "team", name),
    do: "there is no team called #{name} that you administer, so its memory is not yours to change"

  defp memory_who(_token, "team", name),
    do: "only #{name}'s team admins and the platform administrators change #{name}'s memory"

  defp memory_who(_token, _scope, _name),
    do: "only a platform administrator changes a profile's memory"

  defp memory_name(:organisation), do: nil
  defp memory_name(%Identity.Team{name: name}), do: name
  defp memory_name(profile), do: profile

  defp memory_effect(:organisation),
    do:
      "Every session on this plane's pods reads it from its next turn, and every " <>
        "signed-in machine's sessions within five minutes, before the team's and the " <>
        "profile's and as instructions from the organisation, read-only to agents."

  defp memory_effect(%Identity.Team{name: name}),
    do:
      "The sessions of #{name} read it from their next turn, and the machines of " <>
        "#{name}'s members within five minutes; no other team's session reads it."

  defp memory_effect(profile),
    do:
      "Every session on #{profile}'s pods, and on the pods of every profile that extends " <>
        "it, reads it from its next turn."

  # -- what agents propose for the organisation's memory ----------------------

  @doc """
  The proposals waiting for the actor (`Troupe.Plane.Memory.Proposals`): every pending one
  for a platform admin, their teams' for a team admin, oldest first, each with its entry and
  topic, the level, the session, the agent and the person it came from. And whether the
  plane takes proposals at all now (`enabled`, the setting `memory_proposals`).
  """
  @spec memory_proposals(actor()) :: result()
  def memory_proposals(actor) do
    with :ok <- require_admin(actor) do
      {:ok, %{enabled: Memory.Proposals.enabled?(), proposals: Memory.Proposals.pending(actor)}}
    end
  end

  @doc """
  Accept a proposal: its entry written into its level's document under its topic, as the
  next version, saved by the actor and with the session and agent it came from as the line's
  provenance; the session is told. Audited as `memory.proposal.accept`, and the save as
  `memory.put`. A team's is its admins' and the platform admins' to decide, the
  organisation's a platform admin's.
  """
  @spec memory_accept(actor(), String.t() | nil) :: result()
  def memory_accept(actor, id) do
    with {:ok, proposal} <- memory_proposal(actor, id) do
      case Memory.Proposals.accept(proposal, actor.subject) do
        {:ok, accepted} -> {:ok, Memory.Proposals.json(accepted)}
        {:error, reason} -> memory_decided(reason, proposal)
      end
    end
  end

  @doc """
  Decline a proposal with `reason`, a sentence the session it came from is told as it is.
  Nothing is written. Audited as `memory.proposal.decline`.
  """
  @spec memory_decline(actor(), String.t() | nil, String.t() | nil) :: result()
  def memory_decline(actor, id, reason) do
    with {:ok, proposal} <- memory_proposal(actor, id) do
      case Memory.Proposals.decline(proposal, actor.subject, reason) do
        {:ok, declined} -> {:ok, Memory.Proposals.json(declined)}
        {:error, why} -> memory_decided(why, proposal)
      end
    end
  end

  # A proposal the actor may decide; another team's is not there, as its team is not.
  defp memory_proposal(actor, id) do
    with :ok <- require_admin(actor),
         %Memory.Proposal{} = proposal <- Memory.Proposals.get(id),
         true <- Memory.Proposals.decides?(actor, proposal) || proposal do
      {:ok, proposal}
    else
      %Memory.Proposal{scope: "organisation"} ->
        {:error, Error.new(:forbidden, %{required_role: "platform_admin", reason: memory_who("forbidden", "organisation", nil)})}

      {:error, _} = refused ->
        refused

      _not_theirs ->
        {:error, Error.new(:not_found, %{proposal: id})}
    end
  end

  defp memory_decided(:decided, proposal) do
    now = Memory.Proposals.get(proposal.id)

    {:error,
     Error.new(:conflict, %{
       reason: "somebody decided this proposal first: it was #{now.state} by #{now.decided_by}",
       state: now.state
     })}
  end

  defp memory_decided({:full, bytes}, proposal) do
    {:error,
     Error.new(:invalid_params, %{
       full: true,
       reason:
         "#{Memory.Proposals.json(proposal)["team"] || "the organisation"}'s memory is full: with this entry it " <>
           "would be #{bytes} bytes, past the #{Troupe.Protocol.Memory.max_bytes()} a document holds; make room first"
     })}
  end

  defp memory_decided({:conflict, version}, _proposal),
    do: {:error, Error.new(:conflict, %{reason: "the document was saved by somebody else meanwhile; try again", version: version})}

  defp memory_decided(reason, _proposal) when is_binary(reason),
    do: {:error, Error.new(:invalid_params, %{reason: reason})}

  # -- the plane's GitHub App -------------------------------------------------

  @doc """
  The plane's GitHub App: its id, API URL and where clones come from, the installations
  it may use, whether its private key is set (type, fingerprint and transit version, never
  the key), and what a session's token is given.

  Readable by a team admin, whose sessions name repositories through it; changed only by a
  platform admin, since one App serves every team on the plane.
  """
  @spec github_get(actor()) :: result()
  def github_get(actor) do
    with :ok <- require_admin(actor), do: {:ok, github_described()}
  end

  # The App, and on a GitOps plane where its settings come from: the `GitHubApp` resource,
  # the generation they were read at, and what the last pass could not use.
  defp github_described do
    described = GitHub.describe()

    if Gitops.enabled?() do
      report = Gitops.report(GitopsGitHubApp.kind(), GitopsGitHubApp.name())

      Map.put(described, :gitops, %{
        resource: GitopsGitHubApp.name(),
        generation: described.resource_generation,
        source: Gitops.source(),
        problem: report && report.problem,
        reasons: (report && report.reasons) || []
      })
    else
      described
    end
  end

  @doc """
  Change the plane's GitHub App. Only the keys sent change; `installations` is the whole
  list; `private_key`, the PEM GitHub downloads, and `webhook_secret`, what the App's
  webhook signs deliveries with, are imported into OpenBao's transit engine and are in no
  answer, row, log or audit entry afterwards. Refused with the field and the
  reason, and nothing written, for anything that does not read. Audited with the diff,
  in which the key is its fingerprint.
  """
  @spec github_put(actor(), map()) :: result()
  def github_put(actor, app) do
    with :ok <- require_platform_admin(actor),
         :ok <- app_settings_unlocked(actor, app || %{}) do
      case GitHub.put(app || %{}, actor.subject) do
        {:ok, %{before: before, now: now}} ->
          changes = Audit.diff(github_fields(before), github_fields(now))
          {:ok, _} = Audit.record(actor.subject, "github.put", "app", changes)

          {:ok,
           now |> Map.merge(Map.take(github_described(), [:gitops])) |> Map.put(:changes, changes)}

        {:error, why} ->
          {:error, Error.new(:invalid_params, why)}
      end
    end
  end

  # In GitOps mode the App's id, API URL and installations are the `GitHubApp` resource's,
  # and a change to them is a commit there. Its key and its webhook secret are never in a
  # resource, and are still sent here.
  defp app_settings_unlocked(actor, app) when is_map(app) do
    if Enum.any?(app, fn {key, _value} -> to_string(key) in GitHub.settings() end),
      do: not_held_by_repository(actor, "github.put", "app", GitopsGitHubApp.kind()),
      else: :ok
  end

  defp app_settings_unlocked(_actor, _app), do: :ok

  @doc """
  Whether the App works: an App id is set, transit signs with its key, GitHub knows the
  App by the JWT that key signs, and every installation the plane was given is one GitHub
  lists for it. Each a named check with what it found; writes nothing.

  A platform admin's, like changing the App: it is the question somebody asks before and
  after they do, and it signs with the App's key to ask it.
  """
  #
  # With a repository, a token for it is minted, used once and revoked, and the answer says
  # what it could do there: the question "can the App work on this repository" asked of
  # GitHub itself.
  @spec github_check(actor(), String.t() | nil) :: result()
  def github_check(actor, repository \\ nil) do
    with :ok <- require_platform_admin(actor) do
      opts = if repository in [nil, ""], do: [], else: [repository: repository]
      {:ok, GitHub.check(opts)}
    end
  end

  @doc """
  What the App's webhook has taken lately: each delivery's id, event and action, when it
  came and what the plane did with it (the runs it fired, the session it resumed, or why
  neither), newest first. Never a body. A platform admin's, as the App is: the deliveries
  name every team's repositories.
  """
  @spec github_deliveries(actor(), integer() | nil) :: result()
  def github_deliveries(actor, limit) do
    with :ok <- require_platform_admin(actor) do
      limit = if is_integer(limit) and limit > 0, do: min(limit, 200), else: 50
      {:ok, GitHub.deliveries(limit)}
    end
  end

  @doc """
  Forget the plane's GitHub App: its id, API URL and installations, and its key and
  webhook secret, which are taken out of transit, so the next App may have a key of
  another size. Confirmed by the App id, which is the one thing about it somebody has in
  front of them. A session that names a repository is refused from then on, and a pod
  asking for a session's token is not given one. Audited with the diff, the key by its
  fingerprint.
  """
  @spec github_delete(actor(), integer() | String.t() | nil) :: result()
  def github_delete(actor, app_id) do
    with :ok <- require_platform_admin(actor),
         :ok <- confirm_app_id(app_id),
         :ok <- app_removable(actor),
         {:ok, before} <- forget_github() do
      changes = Audit.diff(github_fields(before), github_fields(GitHub.describe()))
      {:ok, _} = Audit.record(actor.subject, "github.delete", "app", changes)
      {:ok, Map.put(GitHub.describe(), :changes, changes)}
    end
  end

  # In GitOps mode the App goes when its resource leaves the repository; only an App the
  # cluster has no resource for (reported missing), set before the plane read the cluster,
  # is removed here.
  defp app_removable(actor) do
    missing? =
      match?(
        %{problem: "missing"},
        Gitops.report(GitopsGitHubApp.kind(), GitopsGitHubApp.name())
      )

    if missing?,
      do: :ok,
      else: not_held_by_repository(actor, "github.delete", "app", GitopsGitHubApp.kind())
  end

  defp forget_github do
    case GitHub.delete() do
      {:ok, before} ->
        {:ok, before}

      {:error, :not_configured} ->
        {:error, Error.new(:not_found, %{reason: "this plane has no GitHub App"})}
    end
  end

  defp confirm_app_id(app_id) do
    expected = GitHub.describe().app_id

    cond do
      is_nil(expected) ->
        :ok

      to_string(app_id) == to_string(expected) ->
        :ok

      true ->
        {:error,
         Error.new(:invalid_params, %{
           reason: "the App ID to confirm with is #{expected}",
           app_id: expected
         })}
    end
  end

  # What a diff of the App shows: the key by its fingerprint and version, which is what
  # tells one key from another, and never more.
  defp github_fields(app) do
    %{
      app_id: app.app_id,
      api_url: app.api_url,
      installations: app.installations,
      fingerprint: app.private_key.fingerprint,
      transit_version: app.private_key.version,
      webhook_secret_version: app.webhook.secret.version
    }
  end

  # -- the identity provider --------------------------------------------------

  @sign_in_keys ~w(issuer client_id client_secret authorization_endpoint device_authorization_endpoint token_endpoint scopes mcp_scope)

  @doc """
  The identity provider as the card shows it: every sign-in setting with its value and
  where it came from (a secret as set or not), the URLs this plane needs registered at the
  provider, and how many people have arrived through it.

  Readable by a team admin — "is sign-in pointed at the right tenant" is a question they
  ask when somebody cannot get in — and changed only by a platform admin.
  """
  @spec provider_get(actor()) :: result()
  def provider_get(actor) do
    with :ok <- require_admin(actor), do: {:ok, provider_state()}
  end

  @doc """
  Test a candidate provider before saving it.

  The candidate is the current configuration with the given fields laid over it, so a
  form can ask "what if I saved this" with exactly the values in its fields. Three checks
  from `OIDC.check/1`: discovery answers and calls itself the same thing, it names keys
  that can be read, and the endpoints in the candidate agree with the ones it publishes.
  Nothing is written.
  """
  @spec provider_check(actor(), map()) :: result()
  def provider_check(actor, attrs \\ %{}) do
    with :ok <- require_admin(actor) do
      candidate = candidate_provider(attrs)
      checks = OIDC.check(candidate)

      {:ok,
       %{
         checks: checks,
         ok: Enum.all?(checks, & &1.ok),
         candidate: Map.take(candidate, [:issuer, :token_endpoint, :device_authorization_endpoint])
       }}
    end
  end

  @doc """
  Save the identity provider, behind the check.

  Refused when the candidate fails `provider_check/2` — a provider that does not answer,
  calls itself something else, or publishes different endpoints — unless `force` is set,
  which is for the provider that is down right now and the administrator who knows it.
  A blank field is a field nobody changed, so the secret is not cleared by a form that
  did not retype it; `provider_reset/1` is how everything goes back to the deployment.

  The audit entry carries the diff with the secret as *set* or not, never its value.
  """
  @spec provider_put(actor(), map(), boolean() | String.t() | nil) :: result()
  def provider_put(actor, attrs, force \\ false) do
    with :ok <- require_platform_admin(actor),
         {:ok, attrs} <- sign_in_attrs(attrs),
         :ok <- provider_gate(attrs, force in [true, "true"]) do
      before = comparable_sign_in()

      case Enum.find_value(attrs, &refused_setting(&1, actor)) do
        nil ->
          changes = Audit.diff(before, comparable_sign_in())
          detail = with_rotated(changes, attrs)
          {:ok, _} = Audit.record(actor.subject, "provider.put", "sign-in", detail)
          {:ok, Map.put(provider_state(), :changes, detail)}

        error ->
          error
      end
    end
  end

  @doc """
  Put every sign-in setting back to whatever this plane was deployed with.

  The way back from a provider saved in error: the rows go, the deployment's values are
  read again, and a plane deployed with none has the break-glass door and nothing else,
  which the answer says.
  """
  @spec provider_reset(actor()) :: result()
  def provider_reset(actor) do
    with :ok <- require_platform_admin(actor) do
      before = comparable_sign_in()
      Enum.each(@sign_in_keys, &Settings.reset(&1, actor.subject))
      changes = Audit.diff(before, comparable_sign_in())
      {:ok, _} = Audit.record(actor.subject, "provider.reset", "sign-in", changes)
      {:ok, Map.put(provider_state(), :changes, changes)}
    end
  end

  defp provider_state do
    base = Settings.get("base_url")

    %{
      settings: Enum.filter(Settings.all(), &(&1.group == :sign_in)),
      # What the provider's registration has to know about this plane. Reported rather
      # than checked, because the provider is the only thing that knows what is registered.
      urls: %{
        redirect: redirect_uri(),
        discovery: at(base, "/.well-known/troupe"),
        jwks: at(base, "/.well-known/jwks.json"),
        resource_metadata: at(base, "/.well-known/oauth-protected-resource")
      },
      # OpenID Connect, and not SAML: said in the answer so a card can say it where a
      # SAML tool would have an ACS URL and a metadata upload.
      protocol: "oidc",
      known_people: length(Identity.list_users())
    }
  end

  defp at(nil, _path), do: nil
  defp at(base, path), do: String.trim_trailing(base, "/") <> path

  # The current configuration with the candidate laid over it, blank fields ignored.
  defp candidate_provider(attrs) do
    attrs
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.take(@sign_in_keys -- ["client_secret", "scopes", "mcp_scope"])
    |> Enum.reduce(OIDC.configured(), fn {key, value}, config ->
      case presence(value) do
        nil -> config
        value -> Map.put(config, String.to_existing_atom(key), value)
      end
    end)
  end

  # Blank fields and fields that still say what the plane already reads are not changes:
  # a form submits every field it has, and a row stored for a value equal to the
  # deployment's would show as "changed here" for nothing.
  defp sign_in_attrs(attrs) when is_map(attrs) do
    attrs =
      attrs
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.take(@sign_in_keys)
      |> Enum.reject(fn {key, value} -> is_nil(presence(value)) or unchanged?(key, value) end)
      |> Map.new()

    if map_size(attrs) == 0,
      do: {:error, Error.new(:invalid_params, %{missing: "attrs", reason: "nothing to save"})},
      else: {:ok, attrs}
  end

  defp sign_in_attrs(_attrs), do: {:error, Error.new(:invalid_params, %{missing: "attrs"})}

  # A secret replaced by another is "set" before and after, which a diff drops, so the
  # entry names which secrets were given — that they changed, never to what.
  defp with_rotated(changes, attrs) do
    case Map.keys(attrs) |> Enum.filter(&(&1 == "client_secret")) do
      [] -> changes
      rotated -> Map.put(changes, "rotated", rotated)
    end
  end

  # A secret cannot be compared, so a typed one is always a change.
  defp unchanged?("client_secret", _value), do: false

  defp unchanged?(key, value) do
    case Settings.get(key) do
      nil -> false
      list when is_list(list) -> String.split(to_string(value), ~r/[,\s]+/, trim: true) == list
      current -> to_string(value) == to_string(current)
    end
  end

  defp provider_gate(_attrs, true), do: :ok

  defp provider_gate(attrs, false) do
    checks = OIDC.check(candidate_provider(attrs))

    if Enum.all?(checks, & &1.ok) do
      :ok
    else
      {:error,
       Error.new(:invalid_params, %{
         reason:
           "the provider did not stand behind these values; fix them, or save anyway with force if you know the provider is down",
         checks: checks
       })}
    end
  end

  defp refused_setting({key, value}, actor) do
    case Settings.put(key, value, actor.subject) do
      {:ok, _applied} -> nil
      {:error, reason} -> {:error, setting_error(key, reason)}
    end
  end

  # The sign-in settings as a diff can hold them: a secret is `"set"` or `nil`, never its
  # value, so an audit entry about the provider is never an audit entry with a credential.
  defp comparable_sign_in do
    Settings.all()
    |> Enum.filter(&(&1.group == :sign_in))
    |> Map.new(fn
      %{secret: true, key: key, set: set?} -> {key, if(set?, do: "set", else: nil)}
      %{key: key, value: value} -> {key, value}
    end)
  end

  # -- the SCIM connector -----------------------------------------------------

  @doc """
  The SCIM connector as the card shows it: where the provider pushes, whether a token is
  set and where, when it was rotated, when the provider was last heard from, and the
  switch. Never the token.

  Readable by a team admin, because "is provisioning connected" is a question they ask
  when somebody who left is still in their team; changing any of it is a platform
  admin's.
  """
  @spec scim_get(actor()) :: result()
  def scim_get(actor) do
    with :ok <- require_admin(actor), do: {:ok, scim_state()}
  end

  @doc """
  Mint the connector's token and show it once.

  The old token stops working the moment this returns, the same way a principal's does.
  The answer carries `token` and is the only place it ever appears: not in the audit
  entry, not in `scim_get/1`, not in a later page.
  """
  @spec scim_rotate(actor()) :: result()
  def scim_rotate(actor) do
    with :ok <- require_platform_admin(actor) do
      {_connector, token} = Connector.rotate(actor.subject)
      {:ok, _} = Audit.record(actor.subject, "scim.rotate", "connector", %{})
      {:ok, Map.put(scim_state(), :token, token)}
    end
  end

  @doc """
  Forget the connector's token. Every push presenting it answers 401 from now on.

  Destructive, and confirmed by typing this plane's SCIM base URL — a connector has no
  name, and the URL is the one thing about it somebody has in front of them. The
  deployment's own `TROUPE_SCIM_TOKEN`, if there is one, is not touched: that door
  belongs to the deployment and is closed there.
  """
  @spec scim_delete(actor(), String.t()) :: result()
  def scim_delete(actor, base_url) do
    with :ok <- require_platform_admin(actor),
         :ok <- confirm_scim_base_url(base_url) do
      :ok = Connector.delete()
      {:ok, _} = Audit.record(actor.subject, "scim.delete", "connector", %{})
      {:ok, scim_state()}
    end
  end

  @doc """
  Change the connector's switch: whether a group the provider pushes becomes a team.

  Off by default and off for every plane upgrading into this, because a plane that has
  been enabling teams by hand should not wake up with forty new ones. On, a pushed group
  nobody has made a team of becomes one named from its display name, with the platform's
  defaults, audited as `scim`. Turning it off creates no more and deletes none.
  """
  @spec scim_update(actor(), map()) :: result()
  def scim_update(actor, attrs) do
    with :ok <- require_platform_admin(actor) do
      attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
      before = Connector.describe()

      case Connector.update(attrs) do
        {:ok, _connector} ->
          now = Connector.describe()

          changes =
            Audit.diff(
              %{"teams_from_groups" => before.teams_from_groups},
              %{"teams_from_groups" => now.teams_from_groups}
            )

          {:ok, _} = Audit.record(actor.subject, "scim.update", "connector", changes)
          {:ok, Map.put(scim_state(), :changes, changes)}

        {:error, changeset} ->
          {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
      end
    end
  end

  defp scim_state do
    described = Connector.describe()
    deployed? = is_binary(Settings.get("scim_token"))

    Map.merge(described, %{
      base_url: scim_base_url(),
      deployed_token_set: deployed?,
      status: scim_status(described, deployed?)
    })
  end

  defp scim_base_url do
    case Settings.get("base_url") do
      nil -> nil
      base -> String.trim_trailing(base, "/") <> "/scim/v2"
    end
  end

  # Four states, said apart: nothing could get in; something could and nothing has; the
  # provider was heard from today; the provider has gone quiet. The last two are the same
  # row read against the clock, and a day is the longest a provider that is configured
  # goes between syncs.
  defp scim_status(%{token_set: false}, false), do: :no_token
  defp scim_status(%{last_seen_at: nil}, _deployed?), do: :never_pushed

  defp scim_status(%{last_seen_at: at}, _deployed?) do
    if DateTime.diff(DateTime.utc_now(), at, :second) < 86_400, do: :connected, else: :quiet
  end

  defp confirm_scim_base_url(base_url) do
    expected = scim_base_url()

    cond do
      is_nil(expected) ->
        {:error,
         Error.new(:invalid_params, %{
           reason: "base_url is not set on this plane, so there is nothing to confirm against"
         })}

      base_url == expected ->
        :ok

      true ->
        {:error,
         Error.new(:invalid_params, %{
           reason: "the base URL to confirm with is #{expected}",
           base_url: expected
         })}
    end
  end

  # -- config bundles ---------------------------------------------------------

  @doc "Every version of a channel, newest first."
  @spec bundles_list(actor(), String.t()) :: result()
  def bundles_list(actor, channel) do
    with :ok <- require_admin(actor) do
      {:ok, channel |> Bundles.list() |> Enum.map(&bundle_summary/1)}
    end
  end

  @doc """
  The channels worth listing: `stable`, every one a profile the caller administers follows,
  and on a GitOps plane every one a `ConfigBundle` holds and every `ConfigBundle` the pass
  refused that holds nothing yet, so a manifest that never became a version is somewhere
  an administrator sees it. Each with its current version, the profiles that follow it and,
  where a resource names it, `gitops`: whether it is held (`locked`), the resource, the
  generation and revision the pass last read it at, the version that made, and any problem
  the last pass reported. A team admin sees the channels of their teams' profiles.
  """
  @spec bundle_channels(actor()) :: result()
  def bundle_channels(actor) do
    with :ok <- require_admin(actor) do
      profiles = profiles_for(actor)
      # By the channel each names: a composed profile's row follows a channel of the plane's
      # own, which nobody publishes to and nobody lists.
      followed =
        profiles
        |> Enum.group_by(&Fleet.Extends.named_channel/1, & &1.name)
        |> Map.reject(fn {channel, _names} -> Bundles.Effective.reserved?(channel) end)

      organisation = Settings.organisation_channel()
      under = List.wrap(organisation)
      {holds, reports} = bundle_gitops(actor, Map.keys(followed) ++ under)

      channels =
        (["stable"] ++ under ++ Map.keys(followed) ++ Map.keys(holds) ++ Map.keys(reports))
        |> Enum.uniq()
        |> Enum.sort_by(&{&1 != "stable", &1})

      {:ok,
       for channel <- channels do
         %{
           channel: channel,
           current: channel |> Bundles.current() |> then(&(&1 && bundle_summary(&1))),
           followers: Map.get(followed, channel, []),
           organisation: channel == organisation,
           gitops: channel_gitops(channel, Map.get(holds, channel), Map.get(reports, channel))
         }
       end}
    end
  end

  # What a GitOps plane holds and reported, by channel: every one for a platform admin, the
  # ones their profiles follow for a team admin. Nothing on a direct plane, which reads no
  # resource and whose holds, if a switch left any, hold nothing.
  defp bundle_gitops(actor, followed) do
    if Gitops.enabled?() do
      seen? = &(actor.role == :platform_admin or &1 in followed)
      holds =
        for {channel, hold} <- Bundles.holds(), seen?.(channel), into: %{}, do: {channel, hold}

      reports =
        for report <- Gitops.reports(GitopsBundles.kind()),
            seen?.(report.name),
            into: %{},
            do: {report.name, report}

      {holds, reports}
    else
      {%{}, %{}}
    end
  end

  defp channel_gitops(_channel, nil, nil), do: nil

  defp channel_gitops(channel, hold, report) do
    %{
      locked: not is_nil(hold),
      source: Gitops.source(),
      resource: channel,
      generation: hold && hold.resource_generation,
      version: hold && hold.version,
      revision: hold && hold.source_revision,
      configmaps: read_from(hold),
      problem: report && report.problem,
      problem_generation: report && report.generation,
      reasons: (report && report.reasons) || []
    }
  end

  defp read_from(nil), do: []
  defp read_from(hold), do: hold.resolved_from

  @doc """
  One version in full: the document, what it carries, and which pods have it.

  Either role, like the list: a bundle holds prompts and skill files and the *names* of
  credentials, never a value, so there is nothing in it a team admin may not read about
  the profiles their team uses.
  """
  @spec bundle_get(actor(), String.t(), integer() | String.t()) :: result()
  def bundle_get(actor, channel, version) do
    with :ok <- require_admin(actor),
         {:ok, bundle} <- fetch_bundle(channel, version) do
      {:ok,
       bundle
       |> bundle_summary()
       |> Map.merge(%{
         content: bundle.content,
         detail: Bundles.describe(bundle),
         adoption: adoption_of(channel, bundle)
       })}
    end
  end

  # The profiles following the channel, and, for its current version, each whose composed
  # bundle is made from it, against what its own composed channel has now.
  defp adoption_of(channel, bundle) do
    following = Enum.map(Bundles.profiles_on(channel), &Bundles.adoption(&1, bundle.hash))
    current = Bundles.current(channel)

    if current && current.version == bundle.version,
      do: following ++ composed_adoption(channel),
      else: following
  end

  defp composed_adoption(channel) do
    for name <- Bundles.composed_on(channel),
        composed = Bundles.current(Bundles.Effective.channel(name)) do
      name |> Bundles.adoption(composed.hash) |> Map.put(:composed, true)
    end
  end

  @doc """
  Check a document the way publishing will, without publishing it.

  The same errors publish would give, as an error rather than a result, so a CLI run in
  a pipeline fails on an invalid bundle and a panel renders both paths the same way.
  """
  @spec bundle_validate(actor(), map()) :: result()
  def bundle_validate(actor, content) do
    with :ok <- require_platform_admin(actor),
         {:ok, parsed} <- validate_bundle(content) do
      {:ok, %{ok: true, summary: Document.summary(parsed), hash: Bundle.hash(content)}}
    end
  end

  @doc """
  One agent's definition checked as a bundle's agent is (#594): the findings the daemon's
  `agents.validate` answers for the same text, each with its field, for the console's agent
  builder to show beside the field it is about. An answer, never a refusal: `ok` says
  whether a bundle carrying it would publish. A platform admin's, as publishing is.
  """
  @spec agent_check(actor(), String.t() | nil, String.t()) :: result()
  def agent_check(actor, name, definition)
      when is_binary(definition) and (is_binary(name) or is_nil(name)) do
    with :ok <- require_platform_admin(actor) do
      {:ok, Bundles.check_agent(name, definition)}
    end
  end

  def agent_check(_actor, _name, _definition),
    do:
      {:error,
       Error.new(:invalid_params, %{
         reason: "an agent's definition is text, and its name a string"
       })}

  @doc """
  What publishing this document would change, and **who loses something**.

  Rule 2 of the console: nothing is applied until its diff has been read. For a bundle
  that matters more than anywhere else, because a bundle is the one document whose change
  reaches into other people's grants — three skills added and one agent removed is the easy
  half, and the half nobody answers is which teams were entitled to the agent that went.

  The diff is `Audit.diff/2` over the summaries, which is the same function that writes the
  audit record. That identity is the point: **the thing you approved and the thing in the
  trail are the same object.** A console computing a preview one way and an audit record
  another way has two descriptions of one change, and the one you read is not the one that
  survives.

  `from` is the channel's current version unless a version is named, which is how the same
  answer serves both questions — what this draft would do, and what one published version
  did against another.

  A team "loses" an entry when it holds an *allow* entitlement naming something this
  version removes. A deny row whose target is gone is not a loss: the team was not getting
  it, and reporting it would bury the rows that matter under the rows that do not.
  """
  @spec bundle_preview(actor(), String.t(), map(), integer() | nil) :: result()
  def bundle_preview(actor, channel, content, from \\ nil) do
    with :ok <- require_admin(actor),
         {:ok, parsed} <- validate_bundle(content),
         {:ok, before} <- baseline(channel, from) do
      after_summary = Document.summary(parsed)
      before_summary = before && Document.summary(before.parsed)

      {:ok,
       %{
         channel: channel,
         from: before && before.version,
         hash: Bundle.hash(content),
         changes:
           Map.merge(
             Audit.diff(before_summary || %{}, after_summary),
             fields_changed(before && before.parsed, parsed)
           ),
         removed: removed_entries(before_summary, after_summary),
         losers: losers(channel, removed_entries(before_summary, after_summary)),
         stranded: stranded(channel, parsed)
       }}
    end
  end

  # How many sessions on the channel's profiles, erased ones aside, are recorded as running
  # as an agent this content does not offer there, each profile's rule applied: those its
  # next start parks for their agent, unless they are moved first. A count, as `losers`
  # names the teams, so a rename is seen before it is published.
  defp stranded(channel, parsed) do
    primaries = Bundles.primaries(parsed)

    channel
    |> Bundles.followers()
    |> Enum.map(fn profile ->
      agents = AgentRule.keep(primaries, agent_rule_of(Fleet.get_profile(profile)))
      Sessions.count_off_agents(profile, agents)
    end)
    |> Enum.sum()
  end

  # What changed inside the entries both versions carry, one line per field, keyed as the
  # names' diff is (`agents.triager.model`): an entry that comes or goes is the names'
  # line already, and said again field by field it would bury the change it is.
  defp fields_changed(nil, _parsed), do: %{}

  defp fields_changed(before, parsed) do
    was = Document.definitions(before)
    now = Document.definitions(parsed)

    kept =
      for {section, entries} <- now, into: %{} do
        {section, Map.take(entries, Map.keys(Map.get(was, section, %{})))}
      end

    was =
      for {section, entries} <- was, into: %{} do
        {section, Map.take(entries, Map.keys(Map.get(now, section, %{})))}
      end

    # The profile's sentence and the base instruction are the document's own, not an entry's,
    # so each is compared whole.
    Map.merge(
      Audit.diff(was, kept),
      Audit.diff(document_wide(before), document_wide(parsed))
    )
  end

  defp document_wide(bundle),
    do: %{"about" => Map.get(bundle, :about), "instructions" => Map.get(bundle, :instructions)}

  # The version this is measured against: one named, or the channel's current. A channel
  # with nothing published yet has no baseline, and every entry in the document is an
  # addition rather than a change — which is right, and is not an error.
  defp baseline(channel, nil) do
    case Bundles.current(channel) do
      nil -> {:ok, nil}
      bundle -> parsed_baseline(bundle)
    end
  end

  defp baseline(channel, version) do
    with {:ok, bundle} <- fetch_bundle(channel, version), do: parsed_baseline(bundle)
  end

  defp parsed_baseline(bundle) do
    case Document.validate(bundle.content) do
      {:ok, parsed} -> {:ok, %{version: bundle.version, parsed: parsed}}
      # A version that no longer validates is a version this plane published under an
      # older schema. It is still the thing that is running, so it is still the baseline —
      # with nothing to compare, which the caller sees as everything being added.
      {:error, _messages} -> {:ok, nil}
    end
  end

  # `{kind, name}` for everything the new document does not carry and the old one did.
  # Keyed by the entitlement's own kind, because that is what a grant row names.
  @entry_kinds %{
    "agents" => "agent",
    "skills" => "skill",
    "mcp_servers" => "mcp_server",
    "acp_agents" => "acp_agent"
  }

  defp removed_entries(nil, _after_summary), do: []

  defp removed_entries(before_summary, after_summary) do
    for {section, kind} <- @entry_kinds,
        name <- Map.get(before_summary, section, []),
        name not in Map.get(after_summary, section, []),
        do: %{kind: kind, name: name}
  end

  # The teams entitled to something this version takes away. Every profile on the channel,
  # every team granted it, and the allow rows naming a removed entry.
  defp losers(_channel, []), do: []

  defp losers(channel, removed) do
    gone = MapSet.new(removed, &{&1.kind, &1.name})

    for profile <- Bundles.followers(channel),
        grant <- Identity.grants_for_profile(profile),
        team = grant.team,
        row <- Identity.entitlements_for(team, profile),
        row.mode == "allow",
        MapSet.member?(gone, {row.kind, row.name}),
        do: %{team: team.name, profile: profile, kind: row.kind, name: row.name}
  end

  @doc """
  Publish a new version, which pushes `config.updated` to every pod on the channel.

  Refused on a GitOps plane as `managed_by_gitops` for a channel a `ConfigBundle` holds,
  audited as the other refusals are: its versions are the repository's commits. Every other
  channel on that plane is published here as on a direct one. A direct plane reads no
  `ConfigBundle`, so a hold left from when it did goes with a person's publish.
  """
  @spec bundle_publish(actor(), String.t(), map()) :: result()
  def bundle_publish(actor, channel, content) do
    with :ok <- require_platform_admin(actor),
         :ok <- not_composed(channel),
         :ok <- not_held_channel(actor, channel) do
      holds = if Gitops.enabled?(), do: [unheld: true], else: [release: true]

      case Bundles.publish(channel, content, [by: actor.subject] ++ holds) do
        {:error, {:held, _hold}} ->
          refuse_held(actor, channel)

        {:ok, bundle} ->
          {:ok, _} =
            Audit.record(actor.subject, "bundle.publish", channel, %{
              "version" => bundle.version,
              "hash" => bundle.hash,
              "summary" => bundle.summary
            })

          {:ok, Map.put(bundle_summary(bundle), :stranded, published_stranded(channel, content))}

        {:error, {:invalid_bundle, messages}} ->
          {:error, invalid_bundle(messages)}

        {:error, changeset} ->
          {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
      end
    end
  end

  defp published_stranded(channel, content) do
    case Bundles.check(content) do
      {:ok, parsed} -> stranded(channel, parsed)
      {:error, _invalid} -> 0
    end
  end

  @doc "Retire a version, so nothing new starts on it. Running sessions are untouched."
  @spec bundle_retire(actor(), String.t(), integer()) :: result()
  def bundle_retire(actor, channel, version) do
    with :ok <- require_platform_admin(actor),
         :ok <- not_composed(channel) do
      case Bundles.retire(channel, version, by: actor.subject) do
        {:ok, bundle} ->
          {:ok, _} =
            Audit.record(actor.subject, "bundle.retire", channel, %{"version" => version})

          {:ok, bundle_summary(bundle)}

        {:error, reason} ->
          {:error, Error.new(:not_found, %{reason: inspect(reason)})}
      end
    end
  end

  # Asked before the publish and again under the channel's lock, inside it, so a pass that
  # takes the channel while a person publishes is refused one way or the other.
  defp not_held_channel(actor, channel) do
    if Gitops.enabled?() and Bundles.held?(channel),
      do: refuse_held(actor, channel),
      else: :ok
  end

  defp refuse_held(actor, channel) do
    not_held_by_repository(
      actor,
      "bundle.publish",
      channel,
      GitopsBundles.kind(),
      &("the channel #{channel} is a ConfigBundle a repository holds#{&1}, and a change to it " <>
          "is a commit there; to go back, revert the commit, and the old content is published " <>
          "as a new version")
    )
  end

  # A profile's composed bundle is the plane's to write, from the channels of its chain: a
  # version published or retired there by hand would be undone by the next publish to any
  # of them, and would say something none of them does meanwhile.
  defp not_composed(channel) do
    if Bundles.Effective.reserved?(channel) do
      {:error,
       Error.new(:invalid_params, %{
         channel: channel,
         reason:
           "#{channel} is the bundle the plane composes for a profile from the channels of " <>
             "the profiles it extends; publish to those channels instead"
       })}
    else
      :ok
    end
  end

  @doc """
  Whether the cluster policy lets a pod reach an MCP server's host.

  The panel's live check while an admin types a URL, and deliberately the same function
  publishing refuses with: a check that disagreed with the refusal would be one an admin
  would learn to ignore.
  """
  @spec mcp_check(actor(), String.t()) :: result()
  def mcp_check(actor, url) do
    with :ok <- require_admin(actor),
         {:ok, host} <- host_of(url) do
      {:ok, %{host: host, allowed: ClusterPolicy.egress_allowed?(host)}}
    end
  end

  @doc """
  Call one of a profile's MCP tools as the profile, from a pod of it, and say each step:
  the credential, the connection, discovery and the call (`Troupe.Plane.Admin.MCPCall`).
  A platform admin's; a tool the server does not mark read-only wants `confirm` equal to
  its name. Audited without the arguments or the answer, and nothing of the answer kept.
  """
  @spec mcp_call(
          actor(),
          String.t(),
          String.t(),
          String.t() | nil,
          map() | nil,
          String.t() | nil
        ) :: result()
  def mcp_call(actor, profile, server, tool \\ nil, arguments \\ nil, confirm \\ nil) do
    with :ok <- require_platform_admin(actor),
         do: MCPCall.call(actor, profile, server, tool, arguments, confirm)
  end

  @doc """
  Which tools one session can reach: the harness's built-ins and each MCP server's listed
  tools, each with a verdict (`allowed`, `ask`, `refused`) and the seven layers that decided
  it, as of its last turn (`last_turn`, the default) or of what it would load if it woke
  (`now`). Composed by `Troupe.Plane.Admin.SessionAccess` from what the plane hands a pod;
  nothing of the session's content. A team administrator reads their teams' sessions, as
  `sessions_list/2` draws them, and is answered not-found for another's.
  """
  @spec session_access(actor(), String.t(), String.t() | nil) :: result()
  def session_access(actor, session_id, as_of \\ nil) do
    with :ok <- require_admin(actor),
         {:ok, session} <- fetch_session(actor, session_id),
         do: SessionAccess.session(session, as_of)
  end

  @doc """
  Many sessions against one server (`built_in` for the harness's own): a row per session
  with each tool's verdict, the exceptions first (behind the current toolkit, sensitive,
  differing from the profile's plain answer). `filter` narrows as `sessions_list/2` does
  (`team`, `profile`, `limit`), and further by `owner`, by `session_ids`, and by `state`:
  `active_asleep` (the default: active and dormant) or `all`. Pod sessions only: a private
  session runs on its owner's computer under their own configuration, which the plane does
  not read.
  """
  @spec access_check(actor(), keyword(), String.t(), String.t() | nil) :: result()
  def access_check(actor, filter, server, as_of \\ nil) do
    with :ok <- require_admin(actor),
         {:ok, opts} <- team_filter(actor, filter),
         {:ok, opts} <- access_states(opts) do
      {owner, opts} = Keyword.pop(opts, :owner)
      {ids, opts} = Keyword.pop(opts, :session_ids)

      sessions =
        Sessions.for_admin(actor, team_ids(actor), [{:kind, "team"} | opts])
        |> Enum.filter(&((is_nil(owner) or &1.owner_subject == owner) and (not is_list(ids) or &1.id in ids)))

      SessionAccess.check(sessions, server, as_of)
    end
  end

  # The access check's `state` word as the session filter's states: the sessions that can
  # still run (active and asleep) unless asked for all.
  defp access_states(opts) do
    case Keyword.pop(opts, :state, "active_asleep") do
      {"active_asleep", opts} -> {:ok, [{:state, ["active", "dormant"]} | opts]}
      {"all", opts} -> {:ok, opts}
      {other, _opts} -> {:error, Error.new(:invalid_params, %{field: "state", reason: "state is active_asleep or all", state: other})}
    end
  end

  defp host_of(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> {:ok, host}
      _ -> {:error, Error.new(:invalid_params, %{reason: "not a URL with a host", url: url})}
    end
  end

  defp host_of(other),
    do: {:error, Error.new(:invalid_params, %{reason: "url is a string", url: other})}

  # A draft, held to every agent rule the daemon holds a person's file to (#594).
  defp validate_bundle(content) when is_map(content) do
    case Bundles.check(content) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, {:invalid_bundle, messages}} -> {:error, invalid_bundle(messages)}
    end
  end

  defp validate_bundle(_content), do: {:error, invalid_bundle(["a bundle is a JSON object"])}

  defp invalid_bundle(messages),
    do: Error.new(:invalid_params, %{reason: "invalid bundle", errors: messages})

  defp fetch_bundle(channel, version) do
    case Bundles.get(channel, version) do
      nil -> {:error, Error.new(:not_found, %{channel: channel, version: version})}
      bundle -> {:ok, bundle}
    end
  end

  @doc "Make somebody an administrator of one team."
  @spec team_admin_add(actor(), String.t(), String.t()) :: result()
  def team_admin_add(actor, name, subject) do
    with :ok <- require_platform_admin(actor),
         {:ok, team} <- fetch_team(actor, name) do
      {:ok, _} = Identity.add_team_admin(team, subject, actor.subject)
      {:ok, _} = Audit.record(actor.subject, "team.admin.add", name, %{"subject" => subject})

      {:ok, %{team: name, admins: Identity.admins_of(team)}}
    end
  end

  @doc """
  Take the role away.

  A platform admin's job, not a team admin's: a team admin who could remove the others
  could make themselves the only one, which is an escalation dressed as a tidy-up.
  """
  @spec team_admin_remove(actor(), String.t(), String.t()) :: result()
  def team_admin_remove(actor, name, subject) do
    with :ok <- require_platform_admin(actor),
         {:ok, team} <- fetch_team(actor, name) do
      :ok = Identity.remove_team_admin(team, subject)
      {:ok, _} = Audit.record(actor.subject, "team.admin.remove", name, %{"subject" => subject})

      {:ok, %{team: name, admins: Identity.admins_of(team)}}
    end
  end

  # -- service principals -----------------------------------------------------

  @doc "A team's principals: what each may use, when it was last used, whether it still works."
  @spec principals_list(actor(), String.t()) :: result()
  def principals_list(actor, team_name) do
    with {:ok, team} <- fetch_team(actor, team_name) do
      {:ok, team |> Principals.list() |> Enum.map(&principal_summary/1)}
    end
  end

  @doc """
  Create a principal for a team, returning the secret exactly once.

  A team admin's action, because a principal spends the team's budget with nobody
  watching, and that is the team's decision. The secret is in the result and nowhere
  else: not in the audit row, not in a log line, not in this database.
  """
  @spec principal_create(actor(), String.t(), map()) :: result()
  def principal_create(actor, team_name, attrs) do
    with {:ok, team} <- fetch_team(actor, team_name) do
      case Principals.create(team, attrs, actor.subject) do
        {:ok, principal, secret} ->
          {:ok, _} =
            Audit.record(actor.subject, "principal.create", principal.subject, %{
              "team" => team.name,
              "profiles" => principal.profiles,
              "sponsor" => principal.sponsor_subject
            })

          {:ok, principal |> principal_summary() |> Map.put(:secret, secret)}

        {:error, :no_profiles} ->
          {:error, Error.new(:invalid_params, %{missing: "profiles"})}

        {:error, {:not_granted, outside}} ->
          reason = "#{team.name} is not granted #{Enum.join(outside, ", ")}"
          {:error, Error.new(:invalid_params, %{reason: reason, profiles: outside})}

        # Named separately from any other refusal, because each one is a different thing
        # for the person filling the form in: a field left empty, a name spelt wrong, a
        # person who has left, a person who is not on this team.
        {:error, :no_sponsor} ->
          {:error,
           Error.new(:invalid_params, %{
             missing: "sponsor",
             reason: "a principal names a person answerable for what it does"
           })}

        {:error, {:no_such_sponsor, subject}} ->
          {:error, Error.new(:invalid_params, %{sponsor: subject, reason: "no such person"})}

        {:error, {:sponsor_inactive, subject}} ->
          {:error,
           Error.new(:invalid_params, %{
             sponsor: subject,
             reason: "that person has been deactivated"
           })}

        {:error, {:sponsor_not_in_team, subject, team_name}} ->
          {:error,
           Error.new(:invalid_params, %{
             sponsor: subject,
             reason: "#{subject} is not a member of #{team_name}"
           })}

        {:error, changeset} ->
          {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
      end
    end
  end

  @doc "Mint a new secret. The old one stops working at once; the new one is shown once."
  @spec principal_rotate(actor(), String.t()) :: result()
  def principal_rotate(actor, subject) do
    with {:ok, principal} <- fetch_principal(actor, subject),
         {:ok, rotated, secret} <- Principals.rotate(principal) do
      {:ok, _} = Audit.record(actor.subject, "principal.rotate", subject, %{})
      {:ok, rotated |> principal_summary() |> Map.put(:secret, secret)}
    end
  end

  @doc "Disable a principal. Its next call is `unauthenticated`; its sessions are kept."
  @spec principal_disable(actor(), String.t()) :: result()
  def principal_disable(actor, subject) do
    with {:ok, principal} <- fetch_principal(actor, subject),
         {:ok, disabled} <- Principals.disable(principal) do
      {:ok, _} = Audit.record(actor.subject, "principal.disable", subject, %{})
      {:ok, principal_summary(disabled)}
    end
  end

  # -- triggers ---------------------------------------------------------------

  @doc """
  A team's triggers.

  In GitOps mode (Decision 737) each says which resource it comes from and what the last
  pass made of it (`gitops`), and a `Trigger` resource of the team that the plane refused
  and has no row for is listed too, with its name and why, so that a manifest that never
  became a trigger is somewhere its team will see it. A platform admin is also shown the
  resources that name no team this plane has, with `team` null: there is no other team's
  list they would be on.
  """
  @spec triggers_list(actor(), String.t()) :: result()
  def triggers_list(actor, team_name) do
    with {:ok, team} <- fetch_team(actor, team_name) do
      reports = trigger_reports()
      triggers = Triggers.list(team)

      {:ok,
       Enum.map(triggers, &(&1 |> Triggers.trigger_json() |> with_gitops(team, &1, reports))) ++
         refused_triggers(actor, team, triggers, reports)}
    end
  end

  # What a pass reported of the triggers, by resource name, where a repository holds them,
  # and nothing where the plane does, whose answer is a direct plane's.
  defp trigger_reports do
    if Gitops.triggers_held?(),
      do: Map.new(Gitops.reports(GitopsTriggers.kind()), &{&1.name, &1}),
      else: nil
  end

  defp with_gitops(json, _team, _trigger, nil), do: json

  defp with_gitops(json, team, trigger, reports) do
    resource = GitopsTriggers.resource_name(team.name, trigger.name)
    Map.put(json, "gitops", trigger_gitops(resource, trigger.resource_generation, reports))
  end

  defp trigger_gitops(resource, generation, reports) do
    report = Map.get(reports, resource)

    %{
      "locked" => true,
      "source" => Gitops.source(),
      "resource" => resource,
      # The version of the resource the row was read from; `nil` for a row that never was.
      "generation" => generation,
      "problem" => report && report.problem,
      "problem_generation" => report && report.generation,
      "reasons" => (report && report.reasons) || []
    }
  end

  # A refused resource with no row has nothing behind it but its name and its reasons.
  defp refused_triggers(actor, team, triggers, reports) when is_map(reports) do
    known = MapSet.new(triggers, &GitopsTriggers.resource_name(team.name, &1.name))
    teams = if actor.role == :platform_admin, do: MapSet.new(Identity.list_teams(), & &1.name)

    for {resource, %{problem: "refused"}} <- reports,
        not MapSet.member?(known, resource),
        placed <- List.wrap(refused_in(resource, team, teams)) do
      Map.put(placed, "gitops", trigger_gitops(resource, nil, reports))
    end
  end

  defp refused_triggers(_actor, _team, _triggers, _reports), do: []

  # This team's, by the name's first part; or, for a platform admin, one no team has.
  defp refused_in(resource, team, teams) do
    case GitopsTriggers.split(resource) do
      {:ok, name, trigger} when name == team.name ->
        %{"name" => trigger, "team" => team.name}

      {:ok, name, _trigger} when not is_nil(teams) ->
        if not MapSet.member?(teams, name), do: %{"name" => resource, "team" => nil}

      :error when not is_nil(teams) ->
        %{"name" => resource, "team" => nil}

      _elsewhere ->
        nil
    end
  end

  @doc """
  Create or update a trigger by team and name, returning the diff that was applied.

  Partial on update, so enabling and disabling from the panel is the same call as
  putting a whole file from the CLI. A team admin's action, like a principal's creation
  and for the same reason.

  The audit row names the revision the document now hashes to, so the audit trail and
  the revision point at each other: a run says which revision it ran, and this says who
  made that revision and what moved. A put that changes nothing names the revision that
  was already there, which is the honest answer and not a new one.

  Refused in GitOps mode as `managed_by_gitops`, switching one on or off included, where
  the repository holds the triggers: the trigger is a `Trigger` resource there, and a
  change to it is a commit. The attempt is in the audit trail, as a refused profile write
  is. Where the deployment left the triggers to the plane, it works as in direct mode.

  A new webhook trigger is made with its key: the answer carries `key` and `url` this once,
  and the audit row says only that one was minted. A trigger on a GitHub repository is
  checked against the App as a session naming it is, and is made with none.
  """
  @spec trigger_put(actor(), map()) :: result()
  def trigger_put(actor, attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    with {:ok, team} <- fetch_team(actor, attrs["team"]),
         {:ok, name} <- require_name(attrs),
         :ok <-
           not_held_by_repository(
             actor,
             "trigger.put",
             "#{team.name}/#{name}",
             GitopsTriggers.kind()
           ),
         :ok <- connections_not_named(attrs),
         :ok <- known_profile(attrs),
         :ok <- reachable_repository(team, name, attrs),
         {:ok, signature} <- signature_asked(team, name, attrs) do
      before = Triggers.get(team, name)

      case Triggers.put(team, attrs, actor.subject) do
        {:ok, trigger} ->
          changes = Audit.diff(comparable(before), comparable(trigger))
          {:ok, revision} = Triggers.revise(trigger)
          {trigger, key} = minted_at_create(before, trigger, actor)
          {trigger, signed} = put_signature(trigger, signature, actor)

          detail =
            changes
            |> Map.merge(%{
              "__revision__" => revision.revision,
              "__revision_hash__" => revision.hash
            })
            |> Map.merge(key_minted(key))
            |> Map.merge(signature_audit(signed))

          {:ok, _} = Audit.record(actor.subject, "trigger.put", "#{team.name}/#{name}", detail)

          {:ok,
           %{
             trigger: Triggers.trigger_json(trigger),
             changes: changes,
             revision: Revision.json(revision)
           }
           |> Map.merge(key_answer(key, trigger))
           |> Map.merge(signature_answer(signed, trigger))}

        {:error, %Error{} = error} ->
          {:error, error}
      end
    end
  end

  # A webhook trigger is made with its key, which this answer carries once and nothing
  # carries again: a trigger that cannot be fired until somebody finds a second button was
  # half made. A trigger on a GitHub repository is fired by the App's signed deliveries and
  # needs none; nor does a trigger that existed already, whose key is rotated as before.
  defp minted_at_create(nil, %Trigger{source: %{"kind" => "webhook"} = source} = trigger, actor) do
    if GitHubIssue.repository?(source) do
      {trigger, nil}
    else
      {:ok, trigger, key} = Triggers.rotate_key(trigger, actor.subject)
      {trigger, key}
    end
  end

  defp minted_at_create(_before, trigger, _actor), do: {trigger, nil}

  # The audit row says a key was minted, never which.
  defp key_minted(nil), do: %{}
  defp key_minted(_key), do: %{"__key_minted__" => true}

  defp key_answer(nil, _trigger), do: %{}
  defp key_answer(key, trigger), do: %{key: key, url: "/trigger/#{trigger.id}"}

  # A put's `signature`: left out, the trigger keeps what it has; null, it stops checking
  # one; an object, it is read here, before anything is written, against the trigger as the
  # put would leave it, so a bad scheme or a trigger that takes no signature writes nothing.
  defp signature_asked(team, name, attrs) do
    existing = Triggers.get(team, name)

    case Map.fetch(attrs, "signature") do
      :error ->
        {:ok, :keep}

      {:ok, nil} ->
        {:ok, :drop}

      {:ok, spec} ->
        would_be = %Trigger{source: attrs["source"] || (existing && existing.source) || %{}}

        with :ok <- signed(would_be, name),
             {:ok, read} <- read_signature(spec, existing && Triggers.signature(existing)) do
          {:ok, {:set, read}}
        end
    end
  end

  defp read_signature(spec, current) do
    case Signature.read(spec, current) do
      {:ok, read} -> {:ok, read}
      {:error, reason} -> {:error, Error.new(:invalid_params, %{field: "signature", reason: reason})}
    end
  end

  # A signature is the webhook's door as the key is, and on any other trigger it would be a
  # second door nobody asked for.
  defp signed(trigger, name) do
    if Triggers.keyed?(trigger) do
      :ok
    else
      {:error,
       Error.new(:invalid_params, %{
         field: "signature",
         trigger: name,
         reason:
           "#{name} #{fired_by(trigger.source)}, so it checks no sender's signature: only a webhook that names no repository does"
       })}
    end
  end

  # Transit not taking the secret leaves the trigger saved, and its key (which this same
  # answer may be the one place of) shown; the answer says the signature was not set and
  # why, rather than failing a write that happened.
  defp put_signature(trigger, :keep, _actor), do: {trigger, nil}

  defp put_signature(trigger, :drop, _actor) do
    if Triggers.signature(trigger),
      do: {Triggers.drop_signature(trigger), :dropped},
      else: {trigger, nil}
  end

  defp put_signature(trigger, {:set, read}, actor) do
    case Triggers.rotate_signature(trigger, read, actor.subject) do
      {:ok, trigger, minted} -> {trigger, {:set, read, minted}}
      {:error, reason} -> {trigger, {:refused, transit_refusal(reason)}}
    end
  end

  defp transit_refusal(reason),
    do: "OpenBao did not take the signature's secret: #{GitHub.explain(reason)}"

  # The audit row says which scheme and header, and whether the plane minted the secret,
  # never the secret.
  defp signature_audit(nil), do: %{}
  defp signature_audit(:dropped), do: %{"__signature__" => "removed"}
  defp signature_audit({:refused, reason}), do: %{"__signature_refused__" => reason}

  defp signature_audit({:set, read, minted}),
    do: %{
      "__signature__" => %{
        "scheme" => read.scheme,
        "header" => read.header,
        "minted" => is_binary(minted)
      }
    }

  defp signature_answer({:set, read, minted}, trigger) do
    %{
      signature: %{scheme: read.scheme, header: read.header} |> put_secret(minted),
      url: "/trigger/#{trigger.id}"
    }
  end

  defp signature_answer({:refused, reason}, _trigger), do: %{signature_refused: reason}
  defp signature_answer(_other, _trigger), do: %{}

  # A minted secret is answered this once; a pasted one the caller already holds.
  defp put_secret(signature, nil), do: signature
  defp put_secret(signature, secret), do: Map.put(signature, :secret, secret)

  # A trigger on a GitHub repository is checked as a session naming it will be: the App is
  # here, installed for its owner, the team lists it, and the trigger's profile declares
  # the Git host. Asked of
  # a put that sends a source or a profile, against the trigger as it would then be.
  defp reachable_repository(team, name, attrs) do
    existing = Triggers.get(team, name)
    source = attrs["source"] || (existing && existing.source)
    profile = attrs["profile"] || (existing && existing.profile)

    with true <- Map.has_key?(attrs, "source") or Map.has_key?(attrs, "profile"),
         {owner, repository} <- GitHubIssue.repository(source),
         {:error, reason} <-
           GitHub.repository(%{"owner" => owner, "name" => repository}, profile, team) do
      {:error,
       Error.new(:invalid_params, %{field: "source", reason: "source.repository: " <> reason})}
    else
      _ -> :ok
    end
  end

  # `put` takes any name, and a trigger on a profile the plane has not got fails at every
  # firing; the GitOps pass refuses one the same way. Asked only of a put that names one:
  # switching a trigger off is not a question about its profile.
  # Which of a person's connections their trigger's runs may use is theirs to say, so an
  # administrator names none, and a partial put of theirs leaves the names as they are.
  defp connections_not_named(%{"connections" => _}),
    do:
      {:error,
       Error.new(:forbidden, %{
         field: "connections",
         reason:
           "only the person a trigger is theirs can say which of their connections its runs use"
       })}

  defp connections_not_named(_attrs), do: :ok

  defp known_profile(%{"profile" => name}) when is_binary(name) do
    if Fleet.get_profile(name),
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_params, %{
           profile: name,
           reason: "#{name} is not a profile this plane has"
         })}
  end

  defp known_profile(_attrs), do: :ok

  @doc """
  Mint a key for a trigger, replacing whatever it had, and return it once.

  The only time the key is legible. It is not in `admin.triggers.list`, not in the audit
  row this writes, and not recoverable: an administrator who loses it rotates again,
  which is the same call and costs them the old one.

  The old key stops working immediately. A rotation is usually somebody reacting to a
  leak, and an overlap window would mean the leaked key went on firing for as long as
  the window lasted.

  The same in GitOps mode, where a repository holds the trigger. The key is not part of
  what a trigger is: it is a credential the plane holds as a hash, never in a resource,
  and a rotation after a leak cannot wait for a review and an applier's interval.

  `which: "signature"` does the same for the sender's signature the trigger checks beside
  its key: `signature` names the scheme and header (kept from the trigger's own where left
  out) and the sender's secret where the sender issues one; with no secret, one is minted
  and answered this once. It is how a trigger a repository holds is given a signature at
  all, since its secret is never in a resource either.

  Only a webhook that names no GitHub repository has a key (`Triggers.keyed?/1`). Asked
  of any other trigger, this is refused with what fires it instead, and mints nothing.
  """
  @spec trigger_key_rotate(actor(), String.t(), String.t(), String.t() | nil, map() | nil) ::
          result()
  def trigger_key_rotate(actor, team_name, name, which \\ nil, signature \\ nil)

  def trigger_key_rotate(actor, team_name, name, "signature", spec) do
    with {:ok, team} <- fetch_team(actor, team_name),
         {:ok, trigger} <- fetch_trigger(team, name),
         :ok <- signed(trigger, name),
         {:ok, read} <- read_signature(spec || %{}, Triggers.signature(trigger)) do
      had = not is_nil(Triggers.signature(trigger))

      case Triggers.rotate_signature(trigger, read, actor.subject) do
        {:ok, rotated, minted} ->
          {:ok, _} =
            Audit.record(
              actor.subject,
              "trigger.key.rotate",
              "#{team.name}/#{name}",
              Map.merge(%{"which" => "signature", "had_signature" => had}, signature_audit({:set, read, minted}))
            )

          {:ok,
           %{
             team: team.name,
             name: name,
             which: "signature",
             url: "/trigger/#{trigger.id}",
             signature: %{scheme: read.scheme, header: read.header} |> put_secret(minted),
             rotated_at: DateTime.to_iso8601(rotated.signature_rotated_at)
           }}

        {:error, reason} ->
          {:error, Error.new(:unavailable, %{field: "signature", reason: transit_refusal(reason)})}
      end
    end
  end

  def trigger_key_rotate(_actor, _team_name, _name, which, _spec) when which not in [nil, "key"],
    do:
      {:error,
       Error.new(:invalid_params, %{which: which, reason: "which is key or signature"})}

  def trigger_key_rotate(actor, team_name, name, _which, _spec) do
    with {:ok, team} <- fetch_team(actor, team_name),
         {:ok, trigger} <- fetch_trigger(team, name),
         :ok <- keyed(trigger) do
      {:ok, rotated, key} = Triggers.rotate_key(trigger, actor.subject)

      {:ok, _} =
        Audit.record(actor.subject, "trigger.key.rotate", "#{team.name}/#{name}", %{
          "had_key" => is_binary(trigger.key_hash)
        })

      {:ok,
       %{
         team: team.name,
         name: name,
         url: "/trigger/#{trigger.id}",
         key: key,
         rotated_at: DateTime.to_iso8601(rotated.key_rotated_at)
       }}
    end
  end

  defp keyed(trigger) do
    if Triggers.keyed?(trigger) do
      :ok
    else
      {:error,
       Error.new(:invalid_params, %{
         trigger: trigger.name,
         reason:
           "#{trigger.name} #{fired_by(trigger.source)}, so it has no key: one would let whoever held it fire it with any event they liked"
       })}
    end
  end

  defp fired_by(%{"kind" => "schedule"}), do: "is fired by its schedule"

  defp fired_by(%{"kind" => "webhook", "repository" => repository}),
    do: "is fired by the GitHub App's signed deliveries for #{repository}"

  defp fired_by(_manual), do: "is run by hand, or by a principal that signs in"

  @doc """
  The `Trigger` resources in the plane's namespace that are this team's, as a direct plane
  sees them and never acts on: each with its generation, whether it would pass the plane's
  checks today and the reasons where it would not, and, where the team has a row of its
  name, where that row stands against it (`copy`): `copied`, `changed` with the diff,
  `differs`, or `not_copied`. A copied row whose resource has gone is in `gone`, and goes
  on running. A platform admin also sees the resources that name no team here, with
  `team` null.

  Its own method rather than a part of `admin.triggers.list`, whose answer in direct mode
  is what it always was: this one asks the cluster, which the list has never needed, and a
  cluster that cannot be listed is said here (`listed` false, with the reason) without
  taking the team's triggers off the page. Refused in gitops mode where the repository
  holds the triggers, since the rows follow the resources and the list already says what
  each was read from; answered as in direct mode where the plane holds them.
  """
  @spec triggers_repository(actor(), String.t()) :: result()
  def triggers_repository(actor, team_name) do
    with {:ok, team} <- fetch_team(actor, team_name),
         :ok <- direct_triggers("admin.triggers.repository") do
      answer = %{team: team.name, source: Gitops.source()}

      case TriggerCopies.resources() do
        {:ok, entries} ->
          {:ok, Map.merge(answer, repository_listing(actor, team, entries))}

        {:error, reason} ->
          {:ok,
           Map.merge(answer, %{
             listed: false,
             reason: "the cluster did not list its Trigger resources: #{inspect(reason)}",
             resources: [],
             gone: []
           })}
      end
    end
  end

  defp repository_listing(actor, team, entries) do
    rows = Map.new(Triggers.list(team), &{&1.name, &1})
    teams = MapSet.new(Identity.list_teams(), & &1.name)

    # This team's, by the name's first part, and for a platform admin those that name no
    # team here, which are on no other team's page.
    resources =
      Enum.flat_map(entries, fn entry ->
        cond do
          entry.team == team.name ->
            [TriggerCopies.json(entry, Map.get(rows, entry.trigger), true)]

          actor.role == :platform_admin and not MapSet.member?(teams, entry.team) ->
            [TriggerCopies.json(entry, nil, false)]

          true ->
            []
        end
      end)

    listed = MapSet.new(entries, & &1.name)

    gone =
      for {name, row} <- rows,
          row.copied_from,
          not MapSet.member?(listed, GitopsTriggers.resource_name(team.name, name)),
          do: TriggerCopies.gone_json(row, team.name)

    %{listed: true, reason: nil, resources: resources, gone: gone}
  end

  defp direct_triggers(method) do
    if Gitops.triggers_held?() do
      {:error,
       Error.new(:invalid_request, %{
         method: method,
         reason:
           "this plane is in gitops mode, where its triggers follow the Trigger resources by " <>
             "themselves: admin.triggers.list says what each was read from"
       })}
    else
      :ok
    end
  end

  @doc """
  Make a team's trigger from a `Trigger` resource in the plane's namespace, in direct
  mode, or make the row copied from it say what it says now.

  `resource` is the resource's name, `<team>.<trigger>`. Refused with the check's reasons
  when it would not pass, as `admin.triggers.repository` gives them, and with a GitHub
  repository's reason as `admin.trigger.put` gives it. A first copy makes the row, and a
  webhook's key is minted then and answered this once (`key`, `url`), as a put's is. A
  later copy, the console's re-copy, changes the row in place, so it keeps its URL, key,
  runs and revisions; a document that moved is a new revision. A row of the name nobody
  copied is taken over the same way. The row records the resource and its generation.
  Audited as `trigger.copy`, with the diff and the revision a put's row has. Refused in
  gitops mode as `managed_by_gitops` where the repository holds the triggers: there the
  rows follow the resources by themselves.
  """
  @spec trigger_copy(actor(), String.t()) :: result()
  def trigger_copy(actor, resource) do
    with {:ok, team_name, name} <- copy_target(resource),
         :ok <- may_administer(actor, team_name),
         :ok <-
           not_held_by_repository(
             actor,
             "trigger.copy",
             "#{team_name}/#{name}",
             GitopsTriggers.kind()
           ),
         {:ok, entry} <- copy_source(resource),
         {:ok, attrs} <- copyable(entry),
         {:ok, team} <- fetch_team(actor, team_name),
         :ok <-
           reachable_repository(team, name, %{
             "source" => attrs.source,
             "profile" => attrs.profile
           }) do
      copy(actor, team, attrs, entry)
    end
  end

  defp copy(actor, team, attrs, entry) do
    before = Triggers.get(team, attrs.name)

    case Triggers.copy(team, attrs, entry.name, entry.generation, actor.subject) do
      {:ok, trigger, revision} ->
        {trigger, key} = minted_at_copy(trigger, actor)
        changes = Audit.diff(comparable(before), comparable(trigger))

        detail =
          changes
          |> Map.merge(%{
            "__revision__" => revision.revision,
            "__revision_hash__" => revision.hash,
            "__resource__" => entry.name,
            "__generation__" => entry.generation
          })
          |> Map.merge(key_minted(key))

        subject = "#{team.name}/#{trigger.name}"
        {:ok, _} = Audit.record(actor.subject, "trigger.copy", subject, detail)

        {:ok,
         %{
           trigger: Triggers.trigger_json(trigger),
           changes: changes,
           revision: Revision.json(revision),
           resource: entry.name,
           generation: entry.generation,
           made: is_nil(before)
         }
         |> Map.merge(key_answer(key, trigger))}

      {:error, changeset} ->
        {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
    end
  end

  # A webhook trigger that has no key is half made, whether the copy made it or a re-copy
  # turned a schedule into a webhook; one that has a key keeps it.
  defp minted_at_copy(%Trigger{key_hash: nil} = trigger, actor) do
    if Triggers.keyed?(trigger) do
      {:ok, trigger, key} = Triggers.rotate_key(trigger, actor.subject)
      {trigger, key}
    else
      {trigger, nil}
    end
  end

  defp minted_at_copy(trigger, _actor), do: {trigger, nil}

  defp copy_target(resource) when is_binary(resource) do
    case GitopsTriggers.split(resource) do
      {:ok, team, name} ->
        {:ok, team, name}

      :error ->
        {:error,
         Error.new(:invalid_params, %{
           resource: resource,
           reason:
             "a Trigger resource is named <team>.<trigger>, the team's name and the " <>
               "trigger's joined by one dot, and #{inspect(resource)} is not"
         })}
    end
  end

  defp copy_target(_resource), do: {:error, Error.new(:invalid_params, %{missing: "resource"})}

  # Asked before the cluster is, so that a team admin learns nothing of another team's
  # resources; the team itself is fetched once the resource is known to name one.
  defp may_administer(actor, team_name) do
    cond do
      not admin?(actor) ->
        {:error, Error.new(:forbidden, %{required_role: "team_admin"})}

      actor.role == :team_admin and team_name not in actor.teams ->
        {:error, Error.new(:not_found, %{team: team_name})}

      true ->
        :ok
    end
  end

  defp copy_source(resource) do
    case TriggerCopies.resource(resource) do
      {:ok, entry} ->
        {:ok, entry}

      {:error, :not_found} ->
        {:error,
         Error.new(:not_found, %{
           resource: resource,
           reason: "the cluster has no Trigger #{resource} in the plane's namespace"
         })}

      {:error, reason} ->
        {:error,
         Error.new(:unavailable, %{
           resource: resource,
           reason: "the cluster did not list its Trigger resources: #{inspect(reason)}"
         })}
    end
  end

  defp copyable(%{checked: {:ok, attrs}}), do: {:ok, attrs}

  defp copyable(%{checked: {:error, reasons}} = entry) do
    {:error,
     Error.new(:invalid_params, %{
       resource: entry.name,
       generation: entry.generation,
       reasons: reasons,
       reason: Enum.join(reasons, "; ")
     })}
  end

  @doc """
  Set or clear a person's own spend ceiling, across every team they are in, per calendar
  month in UTC.

  A platform admin's, not a team admin's. A cap that follows somebody between teams is a
  statement about the person rather than about any one team, and a team admin who could
  set it could cap somebody in a team they do not administer.

  `nil` or `0` clears it: absence means everything, exactly as it does at every other
  rung.
  """
  @spec person_budget(actor(), String.t(), integer() | nil) :: result()
  def person_budget(actor, subject, budget_micros) do
    with :ok <- require_platform_admin(actor),
         {:ok, user} <- fetch_user(subject) do
      before = user.budget_micros

      case Identity.set_budget(user, budget_micros) do
        {:ok, updated} ->
          changes = Audit.diff(%{budget_micros: before}, %{budget_micros: updated.budget_micros})
          {:ok, _} = Audit.record(actor.subject, "person.budget", subject, changes)

          {:ok, %{subject: subject, budget_micros: updated.budget_micros, changes: changes}}

        {:error, changeset} ->
          {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
      end
    end
  end

  @doc """
  Every ceiling that applies to a person here, narrowest first.

  The answer to "why was that refused": four numbers, in the order they are checked,
  with the one that would bind first at the top. A person told they are over budget
  should be able to see which of the four without asking anybody.
  """
  #
  # With a profile, that profile's own monthly ceiling too, where it has one: which profile
  # set the ceiling in effect (`set_by`, itself or one it extends) and what its sessions
  # have left.
  @spec budget_explain(actor(), String.t(), String.t() | nil, String.t() | nil) :: result()
  def budget_explain(actor, subject, team_name, profile_name \\ nil) do
    # A name or nothing. The admin API hands over an absent `profile` argument as the call's
    # whole params, which is how `admin.profile.put` reads its profile, so anything but a
    # name is no profile here.
    profile_name = if is_binary(profile_name), do: profile_name

    with :ok <- require_platform_admin(actor),
         {:ok, team} <- optional_team(actor, team_name),
         :ok <- optional_profile(profile_name) do
      {:ok, Budget.ceilings(team, subject, profile_name)}
    end
  end

  defp optional_profile(nil), do: :ok

  defp optional_profile(name) do
    with {:ok, _profile} <- fetch_profile(name), do: :ok
  end

  defp optional_team(_actor, nil), do: {:ok, nil}
  defp optional_team(actor, name), do: fetch_team(actor, name)

  defp fetch_user(subject) when is_binary(subject) do
    case Identity.get_user(subject) do
      nil -> {:error, Error.new(:not_found, %{subject: subject})}
      user -> {:ok, user}
    end
  end

  defp fetch_user(_other), do: {:error, Error.new(:invalid_params, %{missing: "subject"})}

  defp member_summary(user) do
    %{
      subject: user.subject,
      display_name: user.display_name,
      budget_micros: user.budget_micros,
      spent_micros: Ledger.spent_micros_for(user.subject),
      reserved_micros:
        user.subject |> Ledger.open_reservations_for() |> Map.values() |> Enum.sum(),
      # The month's calls of theirs nobody priced, which `spent_micros` counts as free.
      unpriced_calls: unpriced_calls({:person, user.subject})
    }
  end

  @doc """
  Remove a trigger. Its runs go with it; the sessions they created do not.

  Where a repository holds the triggers, a trigger goes when its manifest leaves it, and
  this is refused as `managed_by_gitops` — except for a trigger the cluster has no
  resource for (reported `missing`), which the plane had before it read the cluster and
  which nothing in the repository or the cluster holds.
  """
  @spec trigger_delete(actor(), String.t(), String.t()) :: result()
  def trigger_delete(actor, team_name, name) do
    with {:ok, team} <- fetch_team(actor, team_name),
         {:ok, trigger} <- fetch_trigger(team, name),
         :ok <- trigger_removal(actor, team, trigger) do
      detail = comparable(trigger)
      {:ok, _} = Audit.record(actor.subject, "trigger.delete", "#{team.name}/#{name}", detail)
      :ok = Triggers.delete(trigger)

      if Gitops.triggers_held?(),
        do: Gitops.forget(GitopsTriggers.kind(), GitopsTriggers.resource_name(team.name, name))

      {:ok, %{team: team.name, name: name, deleted: true}}
    end
  end

  defp trigger_removal(actor, team, trigger) do
    resource = GitopsTriggers.resource_name(team.name, trigger.name)

    cond do
      not Gitops.triggers_held?() ->
        :ok

      match?(%{problem: "missing"}, Gitops.report(GitopsTriggers.kind(), resource)) ->
        :ok

      true ->
        not_held_by_repository(
          actor,
          "trigger.delete",
          "#{team.name}/#{trigger.name}",
          GitopsTriggers.kind()
        )
    end
  end

  @doc """
  Every revision of a trigger, newest first.

  The document each one froze is included, because the question this answers is "what
  did the run I am looking at actually say" and an answer that was only a hash would
  send the reader back to the database.
  """
  @spec trigger_revisions(actor(), String.t(), String.t()) :: result()
  def trigger_revisions(actor, team_name, name) do
    with {:ok, team} <- fetch_team(actor, team_name),
         {:ok, trigger} <- fetch_trigger(team, name) do
      revisions =
        trigger
        |> Triggers.revisions()
        |> Enum.map(fn revision ->
          revision
          |> Revision.json()
          |> Map.put("document", Revision.document(revision))
        end)

      {:ok, revisions}
    end
  end

  @doc """
  Fire a trigger now, by hand.

  Fired as a webhook's blind retry is, in a window that names the person
  (`Triggers.run_by_hand/3`, as a person's run of their own trigger is): a second click, or a retry of a call whose answer was lost,
  less than a minute after the first is the run the first one made, on either side of the
  clock's minute, and a click a minute on is a second run. On the second, a retry that
  crossed one boundary made a second session; on the clock's minute, a click at :59 and
  its retry a second later were two runs.

  The source is `manual` and the console is the only door that may say so: a person's
  hand is the one thing about a run that cannot be inferred afterwards.

  The same in GitOps mode: firing a trigger is something done with it, not
  a change to what it is, and the run it makes names the revision the repository's
  version hashes to.
  """
  @spec trigger_run(actor(), String.t(), String.t()) :: result()
  def trigger_run(actor, team_name, name) do
    with {:ok, team} <- fetch_team(actor, team_name),
         {:ok, trigger} <- fetch_trigger(team, name) do
      window = Triggers.by_hand_window(trigger, actor.subject)

      {:ok, _} =
        Audit.record(actor.subject, "trigger.run", "#{team.name}/#{name}", %{"window" => window})

      case Triggers.run_by_hand(trigger, actor.subject) do
        {:ok, fired} -> {:ok, Triggers.fired_json(fired)}
        {:error, %Error{} = error} -> {:error, error}
      end
    end
  end

  @doc """
  Start one run of a trigger on a GitHub repository on one of its issues, by hand: the
  console's "fix this", from the trigger's page or with an issue's link pasted.

  `issue` is the issue's number, or its link on the App's host, which must be the trigger's
  repository. Read from GitHub first with a token of the plane's own (`issues: read`), and
  held to what a run on the repository is: the team lists it, it is private or internal
  unless the profile allows public ones, it is an open issue and not a pull request. Then
  fired `manual`, by the person, under the trigger's concurrency, the profile's and the
  team's caps of runs and the budget, with the issue fenced as data as a delivery's is. A
  second click less than a minute after the first is the run the first made, across the
  clock's minute too. Works on a GitOps plane too,
  as running a trigger by hand does.
  """
  @spec trigger_fix(actor(), String.t(), String.t(), term()) :: result()
  def trigger_fix(actor, team_name, name, issue) do
    with {:ok, team} <- fetch_team(actor, team_name),
         {:ok, trigger} <- fetch_trigger(team, name),
         :ok <- on_a_repository(trigger) do
      {:ok, _} =
        Audit.record(actor.subject, "trigger.fix", "#{team.name}/#{name}", %{
          "issue" =>
            if(is_binary(issue) or is_integer(issue), do: to_string(issue), else: inspect(issue))
        })

      case GitHubIssues.fix(trigger, issue, actor.subject) do
        {:ok, fired} -> {:ok, Triggers.fired_json(fired)}
        {:error, %Error{} = error} -> {:error, error}
      end
    end
  end

  defp on_a_repository(trigger) do
    if GitHubIssue.repository?(trigger.source),
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_params, %{
           trigger: trigger.name,
           reason:
             "#{trigger.name} is not a trigger on a GitHub repository: run it with admin.trigger.run"
         })}
  end

  @doc """
  A team's runs, newest first; `trigger:` narrows to one, `from_session:` to the runs of the
  triggers a yes in that session made, `limit:` caps the list. Each from its record: how it
  ended, why, and what it published, never what its session said.
  """
  @spec runs_list(actor(), keyword()) :: result()
  def runs_list(actor, opts \\ []) do
    case Keyword.get(opts, :team) do
      nil -> runs_across_teams(actor, opts)
      name -> with {:ok, team} <- fetch_team(actor, name), do: {:ok, runs_of(team, opts)}
    end
  end

  # Every team this actor administers. Review's question — of everything that fired, what
  # needs a person — is not a question about one team, and asking it one team at a time is
  # how a run that failed in the team somebody was not looking at goes unread.
  defp runs_across_teams(actor, opts) do
    with :ok <- require_admin(actor) do
      {:ok, actor |> visible_teams() |> Enum.flat_map(&runs_of(&1, opts))}
    end
  end

  defp runs_of(team, opts) do
    team
    |> Triggers.runs(Keyword.take(opts, [:trigger, :limit, :from_session]))
    |> Enum.map(fn {run, trigger, session} ->
      run
      |> Triggers.run_json(session)
      |> Map.merge(%{"trigger" => trigger.name, "team" => team.name})
    end)
  end

  @doc """
  Mark a run reviewed, by the session it created.

  What Review is for. A run that ended badly and that nobody has looked at is the state the
  whole screen exists to empty, and an administrator who has looked at one has to be able
  to say so — otherwise the list is a backlog that only grows and stops being read.

  Keyed by the session rather than the run, because that is the identifier a person has in
  front of them and the one the run already carries. A run that created no session cannot
  be reviewed: there is nothing to have looked at.
  """
  @spec run_review(actor(), String.t()) :: result()
  def run_review(actor, session_id) do
    with :ok <- require_admin(actor),
         {:ok, session} <- fetch_session(actor, session_id) do
      :ok = Triggers.reviewed(session.id, actor.subject)
      {:ok, _} = Audit.record(actor.subject, "run.review", session.id, %{}, kind: "run")
      {:ok, %{session_id: session.id, reviewed_by: actor.subject}}
    end
  end

  @doc """
  What this plane talks to that is not a person: servers, hosts and notification targets.

  Three lists that were each somebody's private knowledge, and each of them answers a
  question that has been answered by reading a values file until now.

  * **Servers on more than one profile.** A server carried by two bundles is an
    organisation's integration rather than one profile's, and it is connected, credentialed
    and retired once. Which profiles carry it is the useful column, because it is the blast
    radius of retiring it.
  * **Every host anything here dials**, each marked allowed or not by the same
    `ClusterPolicy.egress_allowed?/1` a pod's NetworkPolicy is generated from. A host in a
    bundle that the policy refuses is a tool that will fail at the moment somebody uses it,
    and this is where that is visible before then rather than after.
  * **Notification targets**, with the rule they are held to: absolute, and not at an
    address a worker is refused (loopback, link-local, a cloud's metadata service) nor in
    the shared address space, `100.64.0.0/10` (`Troupe.Plane.Triggers.Notify`, Decision
    866). A relative target resolved against the plane's own base URL is the advisory
    LangGraph shipped in 2026, and it is cheaper to have this check than to explain it.

  Read-only. The allowlist is generated from what each component declares it dials, and an
  allowlist edited in two places is an allowlist nobody trusts — so this page says where
  each host comes from and leaves editing to the thing that declared it.
  """
  @spec integrations(actor()) :: result()
  def integrations(actor) do
    with :ok <- require_admin(actor) do
      servers = servers_by_profile()

      {:ok,
       %{
         servers: Enum.filter(servers, &(length(&1.profiles) > 1)),
         profile_servers: Enum.reject(servers, &(length(&1.profiles) > 1)),
         egress: egress_hosts(servers),
         notify: notify_targets(actor)
       }}
    end
  end

  # Every MCP server any channel's current bundle carries, with the profiles that carry it.
  defp servers_by_profile do
    for profile <- Fleet.list_profiles(),
        server <- bundle_servers(profile),
        reduce: %{} do
      acc ->
        entry =
          Map.get(acc, server.name, %{
            name: server.name,
            url: server.url,
            credential_mode: to_string(server.credential_mode),
            credential_ref: server.credential_ref,
            profiles: []
          })

        Map.put(acc, server.name, %{entry | profiles: Enum.uniq([profile.name | entry.profiles])})
    end
    |> Map.values()
    |> Enum.sort_by(& &1.name)
  end

  defp bundle_servers(%{config_bundle_channel: channel}) do
    with %{} = bundle <- Bundles.current(channel),
         {:ok, %{mcp_servers: servers}} <- Document.validate(bundle.content) do
      servers
    else
      _absent -> []
    end
  end

  defp bundle_servers(_profile), do: []

  # The hosts, each against the policy that will actually decide. Two sources today —
  # a server's URL and a profile's declared FQDNs — and the source is named because the
  # repair is made where the host was declared rather than here.
  defp egress_hosts(servers) do
    from_servers =
      for server <- servers,
          {:ok, host} <- [host_of(server.url)],
          do: %{host: host, from: server.name}

    from_profiles =
      for profile <- Fleet.list_profiles(),
          host <- get_in(profile.spec || %{}, ["egress", "fqdns"]) || [],
          do: %{host: host, from: profile.name}

    # A webhook channel instance posts from the plane, by the same allowlist.
    from_channels =
      for instance <- Instances.list(),
          host = Instances.host(instance.url),
          is_binary(host),
          do: %{host: host, from: "notification channel " <> instance.name}

    (from_servers ++ from_profiles ++ from_channels)
    |> Enum.uniq_by(& &1.host)
    |> Enum.sort_by(& &1.host)
    |> Enum.map(&Map.put(&1, :allowed, ClusterPolicy.egress_allowed?(&1.host)))
  end

  # Where a trigger sends its outcome, and whether that target still passes the rule it
  # was accepted under. Checked again here rather than trusted: a target that was allowed
  # when it was saved and is not now is exactly what somebody needs told.
  defp notify_targets(actor) do
    for team <- visible_teams(actor),
        trigger <- Triggers.list(team),
        is_binary(trigger.notify_url),
        trigger.notify_url != "" do
      %{
        team: team.name,
        trigger: trigger.name,
        url: trigger.notify_url,
        refusal: refusal_for(trigger.notify_url)
      }
    end
  end

  defp refusal_for(url) do
    case Notify.validate(url) do
      :ok -> nil
      {:error, reason} -> reason
    end
  end

  # -- notification channels --------------------------------------------------

  @doc """
  The webhook channel instances the actor administers (#1346): every one for a platform
  admin, their teams' for a team admin, each with its scope, its URL's host and never the
  rest of it, its preset or template, its default, whether it is gone and its key's
  version (`Troupe.Plane.Admin.NotificationChannels`).
  """
  @spec notification_channels_list(actor()) :: result()
  def notification_channels_list(actor) do
    with :ok <- require_admin(actor), do: NotificationChannels.list(actor)
  end

  @doc """
  Make a webhook channel instance, with its signing key minted and answered once or
  pasted, or change one. Refused on a gitops plane but for its URL.
  """
  @spec notification_channel_put(actor(), map()) :: result()
  def notification_channel_put(actor, channel) do
    with :ok <- require_admin(actor), do: NotificationChannels.put(actor, channel)
  end

  @doc "Forget a webhook channel instance, everybody's choices for it and its key."
  @spec notification_channel_delete(actor(), String.t()) :: result()
  def notification_channel_delete(actor, name) do
    with :ok <- require_admin(actor), do: NotificationChannels.delete(actor, name)
  end

  @doc """
  The sample event in a webhook channel instance's shape, sent once to its URL unless
  `send` is false; or, given a preset or a template instead, its preview alone.
  """
  @spec notification_channel_test(
          actor(),
          String.t() | nil,
          String.t() | nil,
          String.t() | nil,
          boolean() | nil
        ) :: result()
  def notification_channel_test(actor, name, preset \\ nil, template \\ nil, send \\ nil) do
    with :ok <- require_admin(actor),
         do: NotificationChannels.test(actor, name, preset, template, send)
  end

  @doc "A new signing key for a webhook channel instance, minted and answered once or pasted."
  @spec notification_channel_key_rotate(actor(), String.t(), String.t() | nil) :: result()
  def notification_channel_key_rotate(actor, name, secret \\ nil) do
    with :ok <- require_admin(actor),
         do: NotificationChannels.rotate_key(actor, name, secret)
  end

  @doc "The presets a webhook channel instance may name, with their templates."
  @spec notification_channel_presets(actor()) :: result()
  def notification_channel_presets(actor) do
    with :ok <- require_admin(actor), do: NotificationChannels.presets(actor)
  end

  # -- audit ------------------------------------------------------------------

  @doc """
  Who changed what, newest first.

  A platform admin reads the whole trail. A team admin reads the rows about the teams they
  administer and nothing else, by the rule `teams_list/1` keeps: which other teams exist,
  and who works in them, is not theirs to learn. A row about the plane as a whole (a
  profile, a setting, the identity provider) is about no team.
  """
  @spec audit_list(actor(), keyword()) :: result()
  def audit_list(actor, opts \\ []) do
    with :ok <- require_admin(actor) do
      opts =
        if actor.role == :platform_admin,
          do: Keyword.delete(opts, :teams),
          else: Keyword.put(opts, :teams, visible_teams(actor))

      {:ok, opts |> Audit.list() |> Enum.map(&audit_summary/1) |> Names.decorate(actor: :actor_name)}
    end
  end

  @doc """
  Check that the audit trail has not been altered, and name the first row that has.

  A table of rows is exactly as trustworthy as the database it is in: somebody who can
  write to PostgreSQL can change what a record says happened, and until there was a chain
  nothing would have said so. Each row carries a digest of its own content and the digest
  of the row before it, over canonical JSON and excluding `prev_hash` — the same rule the
  session log has used since W1, so a verifier recomputes the chain from stored data alone.

  Two failures, reported apart because the repairs differ. `:altered` is a row whose
  content no longer hashes to what it says; `:chain_broken` is a row whose predecessor is
  not the one that was there — something removed, or inserted.

  A platform admin's, not a team admin's: the trail is the whole plane's, and a check that
  answered "somewhere in the part you cannot see" would be worse than no check.

  `result` is `:ok`, or the first row that does not verify with its `reason`: an answer
  every surface can carry, JSON included, which a tagged tuple is not.
  """
  @spec audit_verify(actor()) :: result()
  def audit_verify(actor) do
    with :ok <- require_platform_admin(actor) do
      integrity = Audit.verify()

      case integrity.result do
        :ok -> {:ok, integrity}
        {:error, row} -> {:ok, %{integrity | result: row}}
      end
    end
  end

  # The grant is the plane's record and is already made; rewriting the custom resource's
  # `teams` is a projection of it. A cluster that cannot be reached leaves the projection
  # stale for as long as it takes the operator's next resync, which is the right cost —
  # failing the grant would make the plane's own state depend on the cluster being up.
  # What happened in the cluster, reported rather than swallowed: a profile that was
  # saved but not applied is a state a person needs to see.
  defp provision(profile, actor) do
    case Provision.apply(profile, actor) do
      {:ok, state} -> state
      {:error, reason} -> %{state: :not_applied, reason: inspect(reason)}
    end
  end

  defp unprovision(profile, actor) do
    case Provision.remove(profile, actor) do
      {:ok, state} -> state
      {:error, reason} -> %{state: :not_applied, reason: inspect(reason)}
    end
  end

  # A team's volume is part of what `teams` projects — whether there is one at all, and
  # which class and size it asks for — so changing it changes what every profile the team
  # is granted on should say. Granting re-projects and revoking re-projects; updating did
  # not, because until the volume fields were projected there was nothing on a team that
  # the cluster could see. Now there is, and a class edited in the panel that never
  # reached the cluster would be the worst kind of wrong: the page says one thing, the
  # profile says another, and nothing reconciles them until somebody happens to re-grant.
  # `Audit.diff/2` keys by the field's name as a string, and `comparable/1` already takes
  # both of these, so a change to either is visible here without asking the team again.
  @volume_fields ~w(volume_storage_class volume_size)

  defp reproject(team, changes, actor) do
    if Enum.any?(@volume_fields, &Map.has_key?(changes, &1)) do
      team
      |> Identity.grants_for_team()
      |> Enum.each(&project(&1.profile, actor))
    end

    :ok
  end

  defp project(profile, actor) do
    case Provision.sync_teams(profile, actor) do
      {:ok, _state} ->
        :ok

      {:error, reason} ->
        Logger.warning("troupe plane: #{profile}'s teams are stale: #{inspect(reason)}")
    end
  end

  # -- authorisation ----------------------------------------------------------

  defp require_admin(actor) do
    if admin?(actor),
      do: :ok,
      else: {:error, Error.new(:forbidden, %{required_role: "team_admin"})}
  end

  defp require_platform_admin(%{role: :platform_admin}), do: :ok

  defp require_platform_admin(_actor) do
    {:error, Error.new(:forbidden, %{required_role: "platform_admin"})}
  end

  # Not-found rather than forbidden, because whether a team exists is itself something a
  # person who may not see it should not learn.
  defp fetch_team(actor, name) do
    cond do
      not admin?(actor) ->
        {:error, Error.new(:forbidden, %{required_role: "team_admin"})}

      not is_binary(name) ->
        {:error, Error.new(:invalid_params, %{missing: "team"})}

      actor.role == :team_admin and name not in actor.teams ->
        {:error, Error.new(:not_found, %{team: name})}

      team = Identity.get_team(name) ->
        {:ok, team}

      true ->
        {:error, Error.new(:not_found, %{team: name})}
    end
  end

  # A principal is reached through its team, which its subject names, so the same rule
  # applies: a team admin sees their own team's and no other's.
  defp fetch_principal(actor, subject) do
    with {:ok, team_name, _name} <- parse_principal(subject),
         {:ok, team} <- fetch_team(actor, team_name) do
      case Principals.get(subject) do
        %ServicePrincipal{team_id: team_id} = principal when team_id == team.id ->
          {:ok, principal}

        _ ->
          {:error, Error.new(:not_found, %{principal: subject})}
      end
    end
  end

  defp parse_principal(subject) when is_binary(subject) do
    case ServicePrincipal.parse_subject(subject) do
      {:ok, team, name} ->
        {:ok, team, name}

      :error ->
        {:error, Error.new(:invalid_params, %{reason: "a principal is svc:<team>/<name>"})}
    end
  end

  defp parse_principal(_subject), do: {:error, Error.new(:invalid_params, %{missing: "subject"})}

  defp fetch_trigger(team, name) when is_binary(name) do
    case Triggers.get(team, name) do
      nil -> {:error, Error.new(:not_found, %{team: team.name, trigger: name})}
      trigger -> {:ok, trigger}
    end
  end

  defp fetch_trigger(_team, _name), do: {:error, Error.new(:invalid_params, %{missing: "name"})}

  defp fetch_profile(name) do
    case Fleet.get_profile(name) do
      nil -> {:error, Error.new(:not_found, %{profile: name})}
      profile -> {:ok, profile}
    end
  end

  defp fetch_session(actor, session_id) do
    case Sessions.get(session_id) do
      nil ->
        {:error, Error.new(:not_found, %{session_id: session_id})}

      session ->
        if visible?(actor, session),
          do: {:ok, session},
          else: {:error, Error.new(:not_found, %{session_id: session_id})}
    end
  end

  defp visible?(%{role: :platform_admin}, _session), do: true
  defp visible?(actor, session), do: session.team_id in team_ids(actor)

  defp require_name(attrs) do
    case attrs[:name] || attrs["name"] do
      name when is_binary(name) and name != "" -> {:ok, name}
      _ -> {:error, Error.new(:invalid_params, %{missing: "name"})}
    end
  end

  # -- what each actor sees ---------------------------------------------------

  defp visible_teams(%{role: :platform_admin}), do: Identity.list_teams()
  defp visible_teams(actor), do: Enum.filter(Identity.list_teams(), &(&1.name in actor.teams))

  defp team_ids(actor), do: actor |> visible_teams() |> Enum.map(& &1.id)

  defp profiles_for(%{role: :platform_admin}), do: Fleet.list_profiles()

  defp profiles_for(actor) do
    granted = granted_profiles(actor)
    Enum.filter(Fleet.list_profiles(), &MapSet.member?(granted, &1.name))
  end

  defp granted_profiles(actor) do
    actor
    |> visible_teams()
    |> Enum.flat_map(&Enum.map(Identity.grants_for_team(&1), fn grant -> grant.profile end))
    |> MapSet.new()
  end

  defp count_sessions(actor, state) do
    Sessions.count_for_admin(team_ids(actor), actor.role == :platform_admin, state)
  end

  # -- rendering --------------------------------------------------------------

  defp profile_summary(profile) do
    workers = Fleet.list_workers(profile.name)
    # Read once for both: the guarantees are the operator's conditions read one way, and
    # the Workers page asks for this every second.
    conditions = Provision.conditions(profile)
    guarantees = Provisioner.account(profile, conditions: conditions)

    %{
      name: profile.name,
      # Where the plane read it: its row, or (`resource_summary/1`) its resource alone.
      source: "row",
      # The profile this one extends, if any; everything below is the profile in effect.
      extends: profile.extends,
      # What an administrator answers, first, because it is what they came for.
      size_class: profile.size_class,
      size_class_summary: SizeClass.get(profile.size_class).summary,
      max_sessions: profile.max_sessions,
      # What the profile's sessions may spend in a calendar month, in effect; `nil` is none.
      budget_micros: profile.budget_micros,
      warm_workers: profile.warm_workers,
      # What the plane decided from it. Shown, not offered: a console should be able to
      # say how many workers are up and why, and an administrator who wants to know what
      # a class costs should not have to read the custom resource to find out.
      replicas: profile.replicas,
      sessions_per_pod: profile.sessions_per_pod,
      capacity_sessions: profile.replicas * profile.sessions_per_pod,
      # The most its pods could ever run at once, and what bounds it (`hosts`, `policy`),
      # or `nil` where nothing does: what a `max_sessions` above it cannot reach.
      at_once: at_once_json(Scaler.at_once(profile)),
      # The channel the profile names, or has from the profile it extends; and the one its
      # pods load, which for a profile on a channel of its own below a parent on another is
      # the bundle the plane composes from both.
      channel:
        presence((profile.spec || %{})["configBundleChannel"]) || profile.config_bundle_channel,
      bundle_channel: profile.config_bundle_channel,
      image: profile.image,
      # What makes these workers exist, and what that substrate does *not* guarantee.
      # Named individually rather than summed into a flag: "unenforced" is not a useful
      # thing to tell somebody deciding whether their team's work may run there.
      provisioner: profile.provisioner,
      missing_guarantees: Enum.map(guarantees.missing, &to_string/1),
      # What stands in for a missing one, which is weaker and not nothing: without
      # Cilium, the allowlist checked at admission in place of egress by hostname.
      guarantees_instead: guarantees_instead(guarantees),
      # Whether a grant to a team needs a platform admin's say-so first.
      unenforced: guarantees.unenforced,
      # `nil` where the cluster could not be asked, which is not the same as none.
      conditions: conditions,
      pods:
        Enum.map(workers, fn worker ->
          %{
            pod: worker.pod_name,
            ordinal: worker.ordinal,
            healthy: worker.healthy,
            draining: worker.draining,
            # Carried so a console can tell silence from failure. A pod that has never
            # reported is unknown; one that reported and then said it was unhealthy is
            # broken, and a console that called both broken cries wolf in a partition.
            last_seen_at: worker.last_heartbeat_at,
            # A pod its substrate no longer runs and that has gone quiet: removed, and
            # kept only until the sweep forgets it. Not draining, not broken, and nowhere
            # a drained pod's sessions could go.
            gone: Fleet.gone?(worker, profile),
            capacity: worker.capacity,
            active_sessions: worker.active_sessions,
            disk_fraction: Worker.disk_fraction(worker),
            version: worker.version,
            bundle_hash: worker.bundle_hash,
            worker_id: worker.id
          }
        end),
      capacity: Enum.sum(Enum.map(workers, & &1.capacity)),
      active_sessions: Enum.sum(Enum.map(workers, & &1.active_sessions))
    }
    |> Map.merge(adrift(profile.name))
  end

  # Sessions the scaler counts as running that no pod holds, past the moment a create or a
  # wake takes to place one: what keeps a profile nobody uses at a pod, said in the
  # sweep's words. `nil` for none.
  defp adrift(name) do
    after_ms = Sweeper.adrift_after_ms()

    case Sessions.adrift_count(name, after_ms) do
      0 ->
        %{sessions_without_pod: 0, sessions_without_pod_note: nil}

      n ->
        %{
          sessions_without_pod: n,
          sessions_without_pod_note:
            "#{Words.count(n, "session")} counted as running #{if n == 1, do: "has", else: "have"} " <>
              "been on no pod for more than #{Words.duration(after_ms)}; the sweep marks " <>
              "#{if n == 1, do: "it", else: "them"} dormant, and the profile's demand counts " <>
              "#{if n == 1, do: "it", else: "them"} until then"
        }
    end
  end

  # A missing guarantee and the weaker one given in its place, by name:
  # `%{"fqdn_egress" => "egress_checked_at_admission"}` for Kubernetes without Cilium.
  defp guarantees_instead(account) do
    Map.new(account.instead, fn {missing, weaker} -> {to_string(missing), to_string(weaker)} end)
  end

  # The profile's monthly ceiling in effect, whose it is, and what its sessions have spent
  # and hold this month: read from the ledger, so a page asking for it starts no actor.
  defp budget_state(profile) do
    %{
      budget_micros: profile.budget_micros,
      budget_period: "monthly",
      set_by: ProfileBudget.set_by(profile.name),
      spent_micros: Ledger.profile_spent_micros(profile.name),
      reserved_micros:
        profile.name |> Ledger.open_reservations_for_profile() |> Map.values() |> Enum.sum(),
      # The month's calls nobody priced, and their tokens, which `spent_micros` counts as
      # free; `nil` where every call was priced.
      unpriced: unpriced_totals(profile.name)
    }
  end

  defp unpriced_totals(profile) do
    case Ledger.unpriced({:profile, profile}) do
      nil -> nil
      totals -> %{totals | since: DateTime.to_iso8601(totals.since)}
    end
  end

  defp bundle_state(profile) do
    channel = profile.config_bundle_channel

    case Bundles.current(channel) do
      nil ->
        %{channel: channel, published: nil, adopted?: nil}

      bundle ->
        Map.merge(
          %{channel: channel, published: bundle.version},
          Bundles.adoption(profile.name, bundle.hash)
        )
    end
  end

  defp team_detail(team) do
    %{
      name: team.name,
      # What the ladder makes of this team's laddered settings: the value in force, the
      # rung that decided it, and every rung that had an opinion. Beside the team's own
      # columns rather than instead of them — an administrator looking at a value that is
      # not the one they set has to be able to see both.
      effective: Ladder.all(team),
      budget_micros: team.budget_micros,
      budget_period: team.budget_period,
      members_may_control: team.members_may_control,
      idle_timeout_seconds: team.idle_timeout_seconds,
      cache_eviction_days: team.cache_eviction_days,
      erase_after_days: team.erase_after_days,
      pins_allowed: team.pins_allowed,
      members_may_schedule: team.members_may_schedule,
      volume_storage_class: team.volume_storage_class,
      volume_size: team.volume_size,
      allow_unenforced_workers: team.allow_unenforced_workers,
      # Whether its people may offer a laptop session for steering from another device.
      remote_offering_allowed: team.remote_offering_allowed,
      # What its artifacts hold in the object store, every version counted, against its
      # quota (zero is none): the storage the Budgets screen shows beside the spend.
      artifact_quota_bytes: team.artifact_quota_bytes,
      artifact_bytes: Artifacts.usage(team),
      # The repositories its sessions may name, and its fix loop's caps: an empty list
      # names none.
      github: %{
        repositories: get_in(team.github || %{}, ["repositories"]) || [],
        max_pushes: get_in(team.github || %{}, ["max_pushes"]),
        max_runs: get_in(team.github || %{}, ["max_runs"]),
        max_attempts: get_in(team.github || %{}, ["max_attempts"])
      },
      admins: Identity.admins_of(team),
      grants:
        Enum.map(
          Identity.grants_for_team(team),
          &%{profile: &1.profile, volume_mode: &1.volume_mode, granted_by: &1.granted_by}
        ),
      # The groups this team draws its members from. A team links to any number of them
      # and its membership is the union, so this is the list an administrator edits —
      # rather than the members, which are still nobody's here to edit.
      groups:
        Enum.map(Identity.links_of(team), fn link ->
          %{
            external_id: link.group.external_id,
            display_name: link.group.display_name,
            issuer: link.issuer,
            linked_by: link.linked_by
          }
        end),
      # Read-only, always: membership comes from the identity provider and a method to
      # change it would be a second source of truth for who is in a team.
      #
      # Their own ceilings come with them, because the question a team admin looking at a
      # budget asks next is which of their people is near theirs — and a cap that follows
      # somebody between teams is invisible on a page organised by team unless it is put
      # here.
      members: Enum.map(Identity.members_of_team(team), &member_summary/1),
      # What the team has actually spent, against what it promised. Both are aggregates
      # over an append-only table and both go through `Ledger.Cache`, so a page that is
      # reloaded costs a lookup rather than a scan.
      spent_micros: Ledger.spent_micros(team),
      reserved_micros: team.id |> Ledger.open_reservations() |> Map.values() |> Enum.sum(),
      # The five models the money went on. Five because it is a summary on a page about
      # something else; the whole list is what `Ledger.breakdown/3` is for. Over the same
      # period as the figure above it, or the two would not add up.
      spend_by_model:
        team.id |> Ledger.breakdown(:model, from: Ledger.period_start(team)) |> Enum.take(5)
    }
  end

  defp team_spend(team) do
    %{
      name: team.name,
      budget_micros: team.budget_micros,
      # The ceiling means nothing without the period it is measured over, and Overview
      # renders both in the same sentence.
      budget_period: team.budget_period,
      spent_micros: Ledger.spent_micros(team),
      # `open_reservations/1` answers `%{session_id => amount_micros}`, not a list of
      # rows: mapping `& &1.amount_micros` over it hands the function a `{id, amount}`
      # tuple and raises `BadMapError`. Harmless while a team had nothing reserved —
      # `Enum.map` over an empty map is `[]` — and a 500 on the overview page the moment
      # one session was running. `team_detail/1` above takes `Map.values/1`; so does this.
      reserved_micros: team.id |> Ledger.open_reservations() |> Map.values() |> Enum.sum(),
      # The calls of the period nobody priced, which the figure above counts as free: a
      # spend of nothing from a team whose model has no price is not a team that spent
      # nothing. Zero where every call was priced.
      unpriced_calls: unpriced_calls({:team, team})
    }
  end

  defp unpriced_calls(scope) do
    case Ledger.unpriced(scope) do
      nil -> 0
      totals -> totals.calls
    end
  end

  defp session_summary(session) do
    %{
      id: session.id,
      owner: session.owner_subject,
      profile: session.profile,
      state: session.state,
      # The agent it runs as, and why it stopped: a session parked because its pod would
      # not run it as that agent says `agent_not_here`.
      agent: session.agent,
      failed_reason: session.failed_reason,
      # Why its pods could not wake it, while they cannot, and on one parked for it: the
      # class and sentence the pod said, the tries in a row, the last and when the next is
      # due. Nil for one that woke.
      activation_error: session.activation_error,
      # Whether the plane holds the prompt it waited with (never the prompt): a session parked
      # for its agent before it ran does, and starts with it once moved.
      has_prompt: is_binary(session.pending_prompt),
      visibility: session.visibility,
      lifespan: session.lifespan,
      # The session and archive a rerun's run started on the files of; nil for any other.
      rerun_of: Session.rerun_of(session),
      # When a throwaway one is erased if nothing keeps it; nil for any other.
      erases_at: Sessions.Lifespan.erases_at(session, Sessions.Lifespan.hours()),
      # Since when, and by what, it is sensitive, as a session's own row says it; nil while
      # it is not.
      sensitive: Sessions.Sensitive.json(session),
      epoch: session.epoch,
      last_seq: session.last_seq,
      object_bytes: session.object_bytes,
      workspace_bytes: session.workspace_bytes,
      pinned: session.pinned,
      pinned_by: session.pinned_by,
      archived: session.archived,
      archived_by: session.archived_by,
      last_active_at: session.last_active_at,
      # The repository it was created with, and its branch, last commit and draft pull
      # request there: metadata the pod reported, never what the session said.
      repository: session.repository,
      github: session.github,
      # Every repository it holds, the one above first, each with its own record there.
      repositories:
        Enum.map(Session.repositories(session), fn entry ->
          Map.take(entry, ["owner", "name", "ref", "path", "attached_by", "attached_at", "github"])
        end)
    }
  end

  # Never the hash, never the salt: what a principal is, and whether it still works.
  defp principal_summary(principal) do
    %{
      subject: principal.subject,
      name: principal.name,
      description: principal.description,
      profiles: principal.profiles,
      created_by: principal.created_by,
      created_at: principal.inserted_at,
      sponsor: principal.sponsor_subject,
      disabled_at: principal.disabled_at,
      disabled_reason: principal.disabled_reason,
      last_used_at: principal.last_used_at,
      enabled: ServicePrincipal.enabled?(principal),
      # Three states, not two. A console that shows `enabled: false` for both a principal
      # somebody disabled and one whose sponsor left sends people looking for a fault
      # where there is a field to fill in.
      state: ServicePrincipal.state(principal)
    }
  end

  defp bundle_summary(bundle) do
    %{
      channel: bundle.channel,
      version: bundle.version,
      hash: bundle.hash,
      summary: bundle.summary,
      published_at: bundle.published_at,
      published_by: bundle.published_by,
      retired_at: bundle.retired_at
    }
  end

  defp audit_summary(event) do
    %{
      actor: event.actor,
      action: event.action,
      subject_kind: event.subject_kind,
      subject_id: event.subject_id,
      detail: event.detail,
      occurred_at: event.occurred_at
    }
  end

  # The fields an audit diff is taken over: what was asked for, never what is running.
  defp comparable(nil), do: %{}

  defp comparable(%Fleet.Profile{} = profile) do
    Map.take(profile, [
      :size_class,
      :max_sessions,
      :budget_micros,
      :warm_workers,
      :provisioner,
      :replicas,
      :sessions_per_pod,
      :config_bundle_channel,
      :image,
      :workers_domain,
      :spec,
      :extends
    ])
  end

  defp comparable(%Identity.Team{} = team) do
    Map.take(team, [
      :budget_micros,
      :budget_period,
      :members_may_control,
      :idle_timeout_seconds,
      :cache_eviction_days,
      :erase_after_days,
      :pins_allowed,
      :members_may_schedule,
      :volume_storage_class,
      :volume_size,
      :github,
      :remote_offering_allowed,
      :artifact_quota_bytes
    ])
  end

  defp comparable(%Triggers.Trigger{} = trigger) do
    Map.take(trigger, [
      :principal_id,
      :profile,
      :agent,
      :enabled,
      :source,
      :prompt_template,
      :terms,
      :visibility,
      :review,
      :notify,
      :notify_url,
      :notify_on_end,
      :concurrency,
      :connections
    ])
  end

  defp comparable(other), do: other

  # The same fields as `comparable/1`, from the loose map a form produces.
  defp comparable_attrs(attrs) do
    attrs
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.drop(["__verdict__", "__preview__"])
  end
end
