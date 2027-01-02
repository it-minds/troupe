defmodule Troupe.Plane.Settings do
  @moduledoc """
  What a platform admin may change about this plane, and where each value comes from.

  Every setting here had a value before this module existed: an environment variable, read
  through `Application.get_env/3` at the point of use. That is the right home for what a
  *deployment* decides and the wrong one for what an *operator* does, and the difference
  showed up the first time it mattered — a plane whose `platform_admin_group` named a group
  nobody was in had no administrator, and no administrator meant no console, and the only
  repair was a Helm change and a rollout. A setting that can lock you out of the thing that
  changes settings should be changeable from behind the break-glass door.

  ## The ordering, which is the whole safety argument

  A stored row **overrides** the deployment; it never replaces it. A setting with no row
  reads whatever the plane was deployed with, and `reset/2` deletes the row rather than
  writing today's default into it — writing it back would freeze this release's default
  into the database and make the next deployment's change invisible. So the deployment
  stays the floor, and the worst a bad setting can do is be reset.

  Some settings are deliberately **not** editable and are here to be read: the audience,
  the base URL, the deployment's own tokens, whether a repository holds the profiles, and
  which claim is the person. Changing those from inside the console is how
  you lock every administrator out at once, and they belong to the deployment for the same
  reason a lock's keyhole is not adjustable from inside the house. They are listed anyway,
  with their values, because "where is this plane's configuration" should have one answer
  and not "some of it is here and the rest is in a values file somebody has".

  The identity provider — issuer, client id, secret, endpoints, scopes — used to be in
  that list and is not any more (Decision 664). The argument for keeping it read-only was
  the lock-out, and the lock-out has three answers that did not exist when the argument
  was made: the break-glass door opens the console without the provider; `reset/2`
  deletes the row and the deployed value is back; and `Admin.provider_put/3` refuses a
  candidate the provider's own discovery does not stand behind unless told to save
  anyway. What stays true is the ladder: the deployment is the floor, a stored value only
  ever overrides it, and the worst a bad one can do is be reset.

  Secrets are listed too and never shown. What is reported is whether one is *set*, which
  is the only thing anybody debugging can act on and the only thing that is not a leak.

  ## Freshness

  Reads go through a small table with a five-second life. `platform_admin_group` is read on
  every administrative request, and the alternative is a query per request for a value that
  changes twice a year. A change is visible immediately on the replica that made it and
  within five seconds everywhere else; a plane where an administrator is added and their
  next click is still refused would be worse than the delay, which is why the writer clears
  its own node rather than waiting.
  """

  use GenServer

  import Ecto.Query

  alias Troupe.Plane.Bundles.Effective
  alias Troupe.Plane.Repo
  alias Troupe.Plane.Settings.Setting
  alias Troupe.Plane.Settings.Stored
  alias Troupe.Plane.Triggers.Notify
  alias Troupe.Protocol.Organisation

  @settings [
    %Setting{
      key: "platform_admin_group",
      label: "Group that administers the platform",
      unit: :text,
      group: :administration,
      type: :string,
      app_key: :platform_admin_group,
      summary: "The identity-provider group whose members administer this whole platform.",
      consequence:
        "Members of this group can do everything here. Setting it to a group you are not in removes your own access at your next request; a break-glass session can put it back.",
      effect: :immediate
    },
    %Setting{
      key: "groups_claim",
      label: "Claim that carries a person's groups",
      unit: :text,
      group: :administration,
      type: :string,
      app_key: :groups_claim,
      fallback: "groups",
      summary: "The claim in an identity token that carries a person's groups.",
      consequence:
        "Wrong, and every login arrives with no groups: nobody is a platform admin and nobody is in a team. Entra ID calls it groups; some providers use roles.",
      effect: :immediate
    },
    # The deployment's, not the console's. In gitops a repository holds the
    # profiles and something outside the plane applies them, which is a fact about how
    # this plane was deployed; a console that could switch it back to direct would be a
    # lock with the key hanging next to it, and a profile it then created would be one
    # the repository never saw and its applier never prunes.
    %Setting{
      key: "provisioning_mode",
      label: "How a profile reaches the cluster",
      unit: :choice,
      choices: [direct: "Direct: this plane applies it", gitops: "Gitops: a repository holds it"],
      group: :provisioning,
      type: :enum,
      values: [:direct, :gitops],
      app_key: :provisioning_mode,
      editable: false,
      fallback: :direct,
      summary:
        "Whether this plane writes profiles to the cluster, or reads them from resources a repository puts there.",
      consequence:
        "In direct the console's profile editor changes the cluster when you apply. In gitops the profiles, the cluster policy and, unless the deployment leaves them to the plane, the triggers are the resources a repository holds and Flux (or anything like it) applies: the console shows them locked, the admin API refuses to change them, and the plane writes only what no repository could know — workers wanted, teams' volumes, MCP servers. Running a trigger by hand and minting its key still work. Deployment only.",
      effect: :restart
    },
    %Setting{
      key: "organisation_channel",
      label: "Channel under every profile's own",
      unit: :text,
      group: :provisioning,
      type: :string,
      summary:
        "The toolkit channel whose agents, skills and MCP servers every profile has, under those of its own channel. Empty for none.",
      consequence:
        "Every profile's toolkit is composed again at once, and again at each publish to this channel. A profile replaces an entry of it only where its own channel's says override: true. Sessions running now keep the version they have.",
      effect: :immediate
    },
    # The deployment's too, for the same reason: which of the two owns a trigger is how the
    # plane was deployed, and a console that could take the triggers back from a repository
    # would make rows its applier never sees.
    %Setting{
      key: "gitops_triggers",
      label: "Who holds the triggers in gitops",
      unit: :choice,
      choices: [
        repository: "Repository: Trigger resources it holds",
        plane: "Plane: made in the console and by members"
      ],
      group: :provisioning,
      type: :enum,
      values: [:repository, :plane],
      app_key: :gitops_triggers,
      editable: false,
      fallback: :repository,
      summary:
        "On a gitops plane, whether the triggers are Trigger resources a repository holds, or rows the plane keeps while the repository holds the profiles and the policy.",
      consequence:
        "In repository the plane's triggers follow the Trigger resources and every write to one is refused. In plane the console, team admins and members (a proposal's yes, their own triggers) write them as on a direct plane, the Trigger resources in the namespace are listed to copy, and the rows a repository made are kept as copies of their resources. Read only in gitops mode. Deployment only.",
      effect: :restart
    },
    %Setting{
      key: "gitops_source",
      label: "Where the profiles come from in gitops",
      unit: :text,
      group: :provisioning,
      type: :string,
      app_key: :gitops_source,
      editable: false,
      summary:
        "Where the profiles and triggers come from in gitops mode, as a person should read it: a repository and a path.",
      consequence:
        "Shown beside Held in a repository, so whoever wants to change a profile or a trigger knows where to go. Display only: the plane neither reads nor writes that repository. Deployment only.",
      effect: :restart
    },
    %Setting{
      key: "default_budget_micros",
      label: "Budget a new team starts with",
      unit: :dollars,
      group: :team_defaults,
      type: :integer,
      fallback: 0,
      summary: "The spend ceiling a team gets when it is enabled.",
      consequence:
        "Only for teams enabled after the change. 0 is unlimited, which is what a team gets today unless you set this.",
      effect: :next_team
    },
    %Setting{
      key: "platform_budget_micros",
      label: "Budget for the platform",
      unit: :dollars,
      group: :administration,
      type: :integer,
      fallback: 0,
      summary: "A ceiling on everything this plane spends in a month. 0 is no ceiling.",
      consequence:
        "Above every team's, and counted over the calendar month in UTC, so it turns over on the 1st. It only ever narrows: where the deployment was given a tighter ceiling, that one binds and this is ignored. A reservation refused here names which of the two it was.",
      effect: :immediate
    },
    %Setting{
      key: "default_person_budget_micros",
      label: "Budget for each person",
      unit: :dollars,
      group: :team_defaults,
      type: :integer,
      fallback: 0,
      summary: "The spend ceiling a person gets per month, across every team.",
      consequence:
        "Applied to people who have not been given one of their own. It counts the calendar month in UTC and turns over on the 1st. 0 is unlimited, which is what everybody gets today unless you set this.",
      effect: :immediate
    },
    %Setting{
      key: "default_budget_period",
      label: "A new team's budget counted over",
      unit: :choice,
      choices: [monthly: "monthly, from the 1st (UTC)", never: "never turns over"],
      group: :team_defaults,
      type: :enum,
      # `Identity.Team.budget_periods/0`, as atoms, and the settings test fails if the two
      # part. `daily` was here once, and every team enabled after somebody chose it was
      # refused, because a team has never accepted it.
      values: [:monthly, :never],
      # An atom, like every other enum's fallback: a setting whose type depends on whether
      # anybody has changed it is a setting every caller has to handle twice.
      fallback: :monthly,
      summary: "The period that ceiling is measured over.",
      consequence:
        "Only for teams enabled after the change. Monthly turns over on the 1st of the month (UTC); a period of never is a ceiling that does not turn over.",
      effect: :next_team
    },
    %Setting{
      key: "default_idle_timeout_seconds",
      label: "Idle before a session goes to sleep",
      unit: :minutes,
      group: :team_defaults,
      type: :integer,
      app_key: :default_idle_timeout_seconds,
      fallback: 1800,
      summary: "The longest a team may let its sessions sit idle before going to sleep.",
      consequence:
        "A ceiling as well as a default: a team may set a shorter timeout and not a longer one, and the Teams page quotes this when it refuses. A session asleep costs nothing and wakes with its history.",
      effect: :immediate
    },
    %Setting{
      key: "default_cache_eviction_days",
      label: "A sleeping session's cache kept",
      unit: :days,
      group: :team_defaults,
      type: :integer,
      app_key: :default_cache_eviction_days,
      fallback: 7,
      summary: "The longest a team may keep a sleeping session's cache.",
      consequence:
        "A ceiling as well as a default. A team may keep a cache for fewer days and not more.",
      effect: :immediate
    },
    %Setting{
      key: "pins_allowed",
      label: "Members may pin a session",
      unit: :switch,
      group: :team_defaults,
      type: :boolean,
      app_key: :pins_allowed,
      fallback: true,
      summary: "Whether teams may let their members pin a session against eviction.",
      consequence:
        "Off here and no team may turn it on, whatever their own setting says. A lower rung may only narrow.",
      effect: :immediate
    },
    %Setting{
      key: "members_may_schedule",
      label: "Members may schedule a report",
      unit: :switch,
      group: :team_defaults,
      type: :boolean,
      app_key: :members_may_schedule,
      fallback: true,
      summary:
        "Whether teams may let a member turn on a trigger the harness proposed in their session, run as their own principal on their budget.",
      consequence:
        "Off here and no team may turn it on, and no session proposes one. A trigger already turned on keeps running.",
      effect: :immediate
    },
    %Setting{
      key: "members_may_control",
      label: "Members may steer a team session",
      unit: :switch,
      group: :team_defaults,
      type: :boolean,
      app_key: :members_may_control,
      fallback: true,
      summary: "Whether teams may let members steer a shared session rather than watch it.",
      consequence:
        "Off here and no team may turn it on. A team that has it on already stops being able to steer at the next request.",
      effect: :immediate
    },
    %Setting{
      key: "managed_permission_rules_only",
      label: "Only the platform's permission rules",
      unit: :switch,
      group: :sessions,
      type: :boolean,
      app_key: :managed_permission_rules_only,
      fallback: false,
      summary: "Ignore a session's own permission rules; only the platform's apply.",
      consequence:
        "A client may still send rules and they change nothing. Turn this on where what a session may do has to be decided by somebody other than the session.",
      effect: :next_session
    },
    %Setting{
      key: "managed_mcp_servers_only",
      label: "Only the profile's MCP servers",
      unit: :switch,
      group: :sessions,
      type: :boolean,
      app_key: :managed_mcp_servers_only,
      fallback: false,
      summary: "Refuse client-hosted tools: only the profile's MCP servers may be used.",
      consequence:
        "`tools.register` is refused with a reason the model can relay, and nothing is registered. A personal connector on somebody's laptop is exactly what this turns off.",
      effect: :next_session
    },
    %Setting{
      key: "default_erase_after_days",
      label: "Erase a session after",
      unit: :days,
      group: :team_defaults,
      type: :integer,
      app_key: :default_erase_after_days,
      fallback: 365,
      summary: "The longest a team may keep its sessions before they are erased.",
      consequence:
        "A ceiling as well as a default: a team may shorten its retention and not lengthen it, which is the direction a retention policy has to be enforceable in. Erasure is irreversible.",
      effect: :immediate
    },
    # How long a throwaway session lasts once it goes quiet (#1209). The organisation's; a
    # team neither narrows nor widens it.
    %Setting{
      key: "throwaway_erase_after_hours",
      label: "Erase a throwaway session after",
      unit: :hours,
      group: :sessions,
      type: :integer,
      fallback: 24,
      summary:
        "How many hours after it last worked a throwaway session is erased, from 1 to 168.",
      consequence:
        "Checked every ten minutes. A session awake, waiting on an approval or a question, kept at the top or waiting for a review is not erased until it is none of those. " <>
          "Erasure is irreversible; each one is in the audit trail as system:lifespan. Normal and persistent sessions are never erased by it.",
      effect: :immediate
    },
    # What an agent may write back above its person's own memory (#55): a proposal for a
    # team's or the organisation's, which an administrator accepts or declines.
    %Setting{
      key: "memory_proposals",
      label: "Agents may propose memory",
      unit: :switch,
      group: :sessions,
      type: :boolean,
      fallback: true,
      summary:
        "Whether an agent's remember may propose an entry for a team's or the organisation's memory, for an administrator to accept or decline.",
      consequence:
        "Off, every proposal is refused with a sentence the agent relays, and nothing waits for review; proposals already waiting stay to be decided. A person's own memory and the repository's are not affected.",
      effect: :immediate
    },
    %Setting{
      key: "default_bundle_channel",
      label: "Channel a new profile follows",
      unit: :text,
      group: :sessions,
      type: :string,
      fallback: "stable",
      summary: "The configuration channel a new profile follows.",
      consequence:
        "A profile with no channel of its own takes this one. Existing profiles keep what they were given.",
      effect: :next_session
    },
    # -- where people sign in: the provider, editable behind a check ------------
    %Setting{
      key: "issuer",
      label: "Identity provider's issuer",
      unit: :url,
      group: :sign_in,
      type: :string,
      app_key: [:oidc, :issuer],
      summary:
        "The identity provider this plane trusts, as it names itself in its discovery document.",
      consequence:
        "Every token is checked against this issuer's keys. Saving one the provider does not answer for is refused unless you say save anyway; a wrong one is undone with reset, and the break-glass door opens this console without any provider.",
      effect: :immediate
    },
    %Setting{
      key: "client_id",
      label: "Client ID",
      unit: :text,
      group: :sign_in,
      type: :string,
      app_key: [:oidc, :client_id],
      summary: "The application registration this plane signs people in as.",
      consequence:
        "The provider will not issue tokens for a client it has no registration for, and a token for another registration is refused here on audience.",
      effect: :immediate
    },
    %Setting{
      key: "client_secret",
      label: "Client secret",
      unit: :text,
      group: :sign_in,
      type: :string,
      app_key: [:oidc, :client_secret],
      secret: true,
      summary:
        "The client secret the plane's own sign-in once redeemed an authorization code with. No longer read: the console signs in as a public client.",
      consequence:
        "None. The plane presents it to nothing now; it is kept this release so a value already stored still lists and can be reset, and goes in the next. Never shown once saved.",
      effect: :immediate
    },
    %Setting{
      key: "authorization_endpoint",
      label: "Authorization endpoint",
      unit: :url,
      group: :sign_in,
      type: :string,
      app_key: [:oidc, :authorization_endpoint],
      summary: "Where the console sends a browser to sign in.",
      consequence:
        "Blank means <issuer>/authorize, which is right for most providers and wrong for Entra.",
      effect: :immediate
    },
    %Setting{
      key: "device_authorization_endpoint",
      label: "Device authorization endpoint",
      unit: :url,
      group: :sign_in,
      type: :string,
      app_key: [:oidc, :device_authorization_endpoint],
      summary:
        "Where the CLI starts the device grant. Published to every client at /.well-known/troupe.",
      consequence:
        "The check compares it with what the provider publishes: an Entra v2 issuer with a v1 endpoint fails every device login with a message about the audience.",
      effect: :immediate
    },
    %Setting{
      key: "token_endpoint",
      label: "Token endpoint",
      unit: :url,
      group: :sign_in,
      type: :string,
      app_key: [:oidc, :token_endpoint],
      summary:
        "Where codes and device grants are exchanged for tokens. Published to every client.",
      consequence: "Checked against the provider's discovery document before it is saved.",
      effect: :immediate
    },
    %Setting{
      key: "scopes",
      label: "Scopes a client asks for",
      unit: :text,
      group: :sign_in,
      type: :list,
      app_key: [:oidc, :scopes],
      fallback: ["openid", "profile", "email", "offline_access"],
      summary: "What a client asks the provider for, separated by spaces or commas.",
      consequence:
        "Groups are not a scope — they are a claim the provider is configured to put in the token — and asking for one makes Entra refuse every sign-in before a password is typed. Leave the default unless the provider says otherwise.",
      effect: :immediate
    },
    %Setting{
      key: "mcp_scope",
      label: "Scope an MCP client asks for",
      unit: :text,
      group: :sign_in,
      type: :string,
      app_key: [:oidc, :mcp_scope],
      summary: "The scope an MCP client is told to ask for.",
      consequence:
        "Blank means <base_url>/mcp/admin, the resource's own name, which is the only name a client may send as RFC 8707's resource. Set it only where the registration exposes another.",
      effect: :immediate
    },
    # The deployment's, not the console's. Changing it re-keys every person
    # at their next sign-in, and there is no reset that puts a re-keyed person back.
    %Setting{
      key: "subject_claim",
      label: "Claim that is the person",
      unit: :text,
      group: :sign_in,
      type: :string,
      app_key: [:oidc, :subject_claim],
      editable: false,
      fallback: "sub",
      summary: "The claim in an identity token that is the person: sub, or oid for Entra ID.",
      consequence:
        "SCIM's externalId has to be the same value. Switched on a plane that has people, each is re-keyed from their old sub to it once, at their next sign-in, and keeps their sessions, grants and teams. Switching back moves nobody back. Deployment only.",
      effect: :restart
    },
    # -- read-only: what this plane was deployed with ---------------------------
    %Setting{
      key: "audience",
      label: "Audience of this plane's tokens",
      unit: :text,
      group: :deployment,
      type: :string,
      app_key: :audience,
      editable: false,
      fallback: "troupe-plane-api",
      summary: "What this plane's own tokens are addressed to.",
      consequence:
        "Deployment only. Workers and the plane must agree, or every token is refused.",
      effect: :restart
    },
    %Setting{
      key: "base_url",
      label: "Address of this plane",
      unit: :url,
      group: :deployment,
      type: :string,
      app_key: :base_url,
      editable: false,
      summary: "The URL this plane believes it is reached at.",
      consequence:
        "Deployment only. The OIDC redirect must match it exactly, which is the usual cause of a sign-in that returns an error instead of a session.",
      effect: :restart
    },
    %Setting{
      key: "scim_token",
      label: "SCIM token",
      unit: :text,
      group: :deployment,
      type: :string,
      app_key: :scim_token,
      editable: false,
      secret: true,
      summary: "The bearer token the identity provider presents when it pushes users and groups.",
      consequence:
        "Deployment only, and never shown. Unset means SCIM is refused and group membership arrives only at login.",
      effect: :restart
    },
    %Setting{
      key: "breakglass_token",
      label: "Break-glass token",
      unit: :text,
      group: :deployment,
      type: :string,
      app_key: [:breakglass, :token],
      editable: false,
      secret: true,
      summary: "The token that opens the break-glass door.",
      consequence:
        "Deployment only, and never shown. Unset means the door is not there at all: /auth/breakglass answers 404 like any other path that does not exist, and discovery says breakglass: false.",
      effect: :restart
    },
    # What a person's own machine should talk to, offered to the clients through
    # `me.client_defaults`. The key is each person's own to paste, and the organisation says
    # in `client_key_help` where one comes from; one that would rather hand a key to
    # everybody who signs in stores it as `client_key`, knowing that whoever can sign in can
    # read it.
    # Every type a machine may be set up with, from the one list of them the clients offer.
    %Setting{
      key: "client_provider",
      label: "Provider for people's machines",
      unit: :choice,
      choices:
        Enum.map(
          Troupe.Protocol.ProviderTypes.named(),
          &{String.to_atom(&1), Troupe.Protocol.ProviderTypes.fetch(&1).label}
        ),
      group: :client_defaults,
      type: :enum,
      values: Enum.map(Troupe.Protocol.ProviderTypes.named(), &String.to_atom/1),
      summary:
        "The provider people's own machines use: " <>
          Enum.join(Troupe.Protocol.ProviderTypes.named(), ", ") <>
          ". A gateway such as LiteLLM is the type of the API it speaks, openai or anthropic.",
      consequence:
        "Unset means the clients offer no organisation defaults at all. Changing it changes what a client pre-fills next time somebody asks; nobody's saved settings change.",
      effect: :immediate
    },
    %Setting{
      key: "client_base_url",
      label: "Provider's address",
      unit: :url,
      group: :client_defaults,
      type: :string,
      summary: "Where that provider is: a gateway's URL, or empty for the provider's own API.",
      consequence:
        "A gateway needs one, and so does azure_openai: the resource's own address. Empty means the provider's own: " <>
          "api.anthropic.com, api.openai.com, a machine's own Ollama at localhost, and so on.",
      effect: :immediate
    },
    %Setting{
      key: "client_auth",
      label: "How the key is presented",
      unit: :choice,
      choices: [api_key: "The provider's own header", bearer: "Authorization: Bearer"],
      group: :client_defaults,
      type: :enum,
      values: [:api_key, :bearer],
      fallback: :api_key,
      summary:
        "How the key is presented: the provider's own header, or Authorization: Bearer for a gateway.",
      consequence:
        "Wrong, and every request from a machine using the defaults is refused as unauthenticated.",
      effect: :immediate
    },
    %Setting{
      key: "client_model_default",
      label: "Default model for clients",
      unit: :text,
      group: :client_defaults,
      type: :string,
      summary: "The model that does the editing, as the provider names it.",
      consequence: "Pre-filled as the default model; empty leaves the client's own choice.",
      effect: :immediate
    },
    %Setting{
      key: "client_model_cheap",
      label: "Cheap model for clients",
      unit: :text,
      group: :client_defaults,
      type: :string,
      summary: "The cheaper model for exploring, summarising and quick questions.",
      consequence: "Pre-filled as the cheap model; empty leaves the client's own choice.",
      effect: :immediate
    },
    %Setting{
      key: "client_model_expensive",
      label: "Expensive model for clients",
      unit: :text,
      group: :client_defaults,
      type: :string,
      summary: "The premium model an orchestrating agent may ask for, if there is one.",
      consequence:
        "Pre-filled as the expensive model; empty means the default model is used for that too.",
      effect: :immediate
    },
    %Setting{
      key: "client_key_help",
      label: "Where a person gets a key",
      unit: :text,
      group: :client_defaults,
      type: :string,
      summary:
        "How a person gets a key, in your words: the address where they mint one, or who to ask, " <>
          "such as \"open a ticket at the helpdesk\".",
      consequence:
        "Shown beside the key field in the terminal and the desktop app wherever a key is asked for, " <>
          "and on This computer. An address is shown as a link. Empty says nothing.",
      effect: :immediate
    },
    %Setting{
      key: "client_key",
      label: "Key for everybody",
      unit: :text,
      group: :client_defaults,
      type: :string,
      secret: true,
      summary:
        "A key handed to everybody who signs in, for an organisation that does not want personal keys. " <>
          "Empty means each person pastes their own.",
      consequence:
        "Whoever can sign in to this plane can read it, so it is one key for everybody, with that key's " <>
          "limits and that key's bill. A machine takes it below its person's own settings, so a key " <>
          "somebody pasted themselves still wins; it reaches signed-in machines within a minute and " <>
          "goes from them when it is cleared.",
      effect: :immediate
    },
    # What people's own machines may not go past: a JSON object of the keys
    # `Troupe.Protocol.Organisation` lists, and nothing else.
    %Setting{
      key: "client_enforced",
      label: "What machines may not go past",
      unit: :text,
      group: :client_defaults,
      type: :enforced,
      summary:
        "What people's own machines may not go past, as a JSON object: " <>
          ~s|{"approvals": "deny", "max_turns": 100}. | <>
          "The keys it may hold: " <> Enum.join(Troupe.Protocol.Organisation.keys(), ", ") <> ".",
      consequence:
        "A number is a ceiling a machine may lower and not raise; approvals and the two managed switches may be " <>
          "tightened and not loosened; a provider or URL is fixed. A signed-in machine takes it within a minute, " <>
          "a running session at its next turn, and holds to its last copy offline. Any other key is refused.",
      effect: :immediate
    },
    # Where people's machines download releases from (#657): what the plane's signed
    # `me.client_versions` names as `release.url`, each release at `<url>/v<version>/`.
    %Setting{
      key: "client_release_url",
      label: "Where machines get releases",
      unit: :url,
      group: :releases,
      type: :string,
      summary:
        "Where people's machines download releases from, each at <url>/v<version>/ as GitHub lays them out: " <>
          "this plane's own /downloads (the releases mirrored into its object store, on Integrations), " <>
          "a mirror, or empty for GitHub's.",
      consequence:
        "troupe update and the desktop app install from here, and only what the release key signed: a mirror " <>
          "cannot change a release, only fail to serve it. Empty means GitHub, which a closed network cannot reach.",
      effect: :immediate
    },
    # Artifacts (#62): pages and files people and agents publish, served from a host of
    # their own. Whether there are any, and who may put one before the whole organisation.
    %Setting{
      key: "artifacts_enabled",
      label: "Artifacts may be published",
      unit: :switch,
      group: :artifacts,
      type: :boolean,
      fallback: true,
      summary: "Whether people and agents may publish artifacts here, and anybody may open one.",
      consequence:
        "Off, every publish is refused, the gallery lists nothing and the artifacts host answers 404. " <>
          "What was published stays in the object store and comes back when it is on again.",
      effect: :immediate
    },
    %Setting{
      key: "artifacts_publish_organisation",
      label: "Who may publish to the whole organisation",
      unit: :choice,
      choices: [everyone: "Everyone", platform_admins: "Platform admins only"],
      group: :artifacts,
      type: :enum,
      values: [:everyone, :platform_admins],
      fallback: :everyone,
      summary: "Who may publish an artifact the whole organisation sees.",
      consequence:
        "platform_admins refuses everybody else's organisation-wide publish and points them at a team or a profile's " <>
          "people instead. Artifacts published already keep their visibility.",
      effect: :immediate
    },
    %Setting{
      key: "artifacts_public_links",
      label: "Public links to artifacts",
      unit: :switch,
      group: :artifacts,
      type: :boolean,
      fallback: false,
      summary:
        "Whether an artifact's owner may make a public link, which opens it for anybody who has it, signed in or not.",
      consequence:
        "On, an owner may make view-only public links that expire within 90 days, and switch an artifact's off. " <>
          "Off, none is made and every one made already stops opening; links that honour sign-in work either way.",
      effect: :immediate
    },
    # How long what was published is kept (#981): both off, nothing is ever removed but by
    # its owner or a takedown. The organisation's alone; a team neither narrows nor widens it.
    %Setting{
      key: "artifacts_keep_versions_days",
      label: "Old versions of an artifact kept",
      unit: :days_or_off,
      group: :artifacts,
      type: :integer,
      fallback: 0,
      summary:
        "How many days a version older than the newest is kept before it is removed, its files with it. 0 is off: every version is kept.",
      consequence:
        "Checked every hour. The newest version and the one an owner pinned are never removed. Each removal is in the audit trail; " <>
          "a removed version cannot be opened or rolled back to. The whole organisation's: a team cannot change it yet.",
      effect: :immediate
    },
    %Setting{
      key: "artifacts_keep_unopened_days",
      label: "An artifact nobody opens kept",
      unit: :days_or_off,
      group: :artifacts,
      type: :integer,
      fallback: 0,
      summary:
        "How many days an artifact is kept after it was last opened, published or changed, before it is removed whole. 0 is off: it is kept.",
      consequence:
        "Checked every hour; opening it starts the count again. It goes as a delete would: every version, its files, its links and its comments, " <>
          "in the audit trail. While artifacts are off nothing is removed. The whole organisation's: a team cannot change it yet.",
      effect: :immediate
    },
    # How long the plane keeps its per-minute record of each profile's pods and sessions
    # (`Fleet.History`). Days, never off: a record kept for ever is one nobody chose the
    # size of.
    %Setting{
      key: "fleet_history_days",
      label: "How long the record of the pods' use is kept",
      unit: :days,
      group: :fleet,
      type: :integer,
      fallback: 30,
      summary:
        "How many days the plane keeps its record of each profile's pods and sessions, a row a minute, which each profile's page draws for sizing it.",
      consequence:
        "Checked every hour: a minute older than this is deleted and cannot be had back. Each profile keeps about 1,440 rows a day and each of its pods as many, " <>
          "so a longer period is more of the plane's database. From 1 to 366 days.",
      effect: :immediate
    },
    # How long what people sent as feedback is kept (#1542): off, until somebody chooses a
    # period. The organisation's alone, as the artifacts' periods are.
    %Setting{
      key: "feedback_keep_days",
      label: "Feedback kept",
      unit: :days_or_off,
      group: :feedback,
      type: :integer,
      fallback: 0,
      summary:
        "How many days feedback is kept after it was sent, whatever became of it, before it is removed. 0 is off: it is kept.",
      consequence:
        "Checked every hour. A removed row cannot be had back, and an issue raised from it stays where it was opened. " <>
          "The whole organisation's: a team cannot change it.",
      effect: :immediate
    },
    # Web Push (#1315): a browser told a trigger's run ended with the app closed. Off until
    # somebody decides the plane may talk to the browsers' push services, which are hosts
    # outside the deployment.
    %Setting{
      key: "web_push",
      label: "Tell people's browsers through Web Push",
      unit: :switch,
      group: :notifications,
      type: :boolean,
      fallback: false,
      summary:
        "Whether a person may have a browser of theirs, a phone's included, told that a trigger's run ended while the app is closed.",
      consequence:
        "On, the plane sends each message to the push service the browser names: Google's, Mozilla's or Apple's, outside the deployment, " <>
          "so those hosts must be on the egress allowlist. A message says which run ended and how, never what its session said. " <>
          "Off, nothing is sent, and a browser that subscribed is told nothing until it is on again.",
      effect: :immediate
    },
    # Chat channels (#1455): withheld until the person-facing part is redesigned (#1456). Off,
    # the plane posts to no webhook channel and offers none; the channels and the choices
    # people made stay, so an administrator may set one up ahead.
    %Setting{
      key: "chat_channels",
      label: "Chat channels",
      unit: :switch,
      group: :notifications,
      type: :boolean,
      fallback: false,
      summary: "Webhook channels (Teams, Slack, Rocket.Chat, a relay) may reach people.",
      consequence:
        "Off: nothing is posted to any webhook channel, the apps show no chat section, and the person-facing part is being redesigned (#1456). " <>
          "On: as before, with the choices people made kept. Either way a channel marked as accepting content takes what agents post to it.",
      effect: :immediate
    },
    # The plane's own model (`Troupe.Plane.Assistant`): off until somebody decides the plane
    # may spend the deployment's key, and each purpose a switch of its own under it.
    %Setting{
      key: "assistant",
      label: "The plane may ask a model",
      unit: :switch,
      group: :assistant,
      type: :boolean,
      fallback: false,
      summary:
        "Whether the plane may ask a model of its own, for the purposes below that are on. Never a session's words: what the plane already holds.",
      consequence:
        "Every call spends on the deployment's key, TROUPE_ASSISTANT_KEY, and is kept in the plane's record of its calls; no team's or person's budget counts it. " <>
          "On with the key, the address or the model missing, every ask answers not configured.",
      effect: :immediate
    },
    %Setting{
      key: "assistant_provider",
      label: "Provider of the plane's model",
      unit: :choice,
      choices:
        Enum.map(
          Troupe.Plane.Assistant.providers(),
          &{&1, Troupe.Protocol.ProviderTypes.fetch(&1).label}
        ),
      group: :assistant,
      type: :enum,
      values: Troupe.Plane.Assistant.providers(),
      fallback: :openai,
      summary:
        "The type of API the plane asks, one that speaks OpenAI's Chat Completions: " <>
          Enum.map_join(Troupe.Plane.Assistant.providers(), ", ", &to_string/1) <>
          ". A gateway such as LiteLLM is openai with its address; anthropic is reached through one.",
      consequence:
        "The type picks the default address, the header the key goes in and Azure's api-version. A gateway, openai with an address, is also told troupe-plane, the version and the purpose in LiteLLM's metadata.",
      effect: :immediate
    },
    %Setting{
      key: "assistant_base_url",
      label: "Address of the plane's model",
      unit: :url,
      group: :assistant,
      type: :string,
      summary:
        "Where the provider is: a gateway's URL, Azure's resource, an Ollama server; empty for the provider's own API.",
      consequence:
        "Held to what a trigger's notify_url is: absolute, not loopback, link-local, unspecified or a cloud metadata address, by name and by every address it resolves to, at save and again at every call, no redirect followed. " <>
          "A model on the cluster's own network is a private address, which passes. The host must be on the plane's egress allowlist.",
      effect: :immediate
    },
    %Setting{
      key: "assistant_auth",
      label: "How the plane presents its key",
      unit: :choice,
      choices: [api_key: "The provider's own header", bearer: "Authorization: Bearer"],
      group: :assistant,
      type: :enum,
      values: [:api_key, :bearer],
      fallback: :api_key,
      summary:
        "How the deployment's key is presented: the provider's own header (api-key for Azure, a bearer token for the rest), or Authorization: Bearer.",
      consequence: "Wrong, and every ask is refused by the provider.",
      effect: :immediate
    },
    %Setting{
      key: "assistant_model",
      label: "The plane's model",
      unit: :text,
      group: :assistant,
      type: :string,
      summary: "The model the plane asks, as the provider names it; for Azure, the deployment's name.",
      consequence: "Empty, and every ask answers not configured.",
      effect: :immediate
    }
  ] ++
    Enum.map(Troupe.Plane.Assistant.purposes(), fn purpose ->
      %Setting{
        key: Troupe.Plane.Assistant.Purpose.setting(purpose),
        label: purpose.label(),
        unit: :switch,
        group: :assistant,
        type: :boolean,
        fallback: false,
        shown_when: "assistant",
        summary: purpose.summary(),
        consequence: purpose.consequence(),
        effect: :immediate
      }
    end)

  @by_key Map.new(@settings, &{&1.key, &1})

  @table __MODULE__
  @ttl_seconds 5

  # The panels of the Settings page, in the order they appear. A group with a heading and
  # a sentence rather than a bare heading: a section called "Provisioning" tells a reader
  # nothing they did not already know from the field beneath it.
  @groups [
    {:administration, "Who administers this platform",
     "Both of these decide whether anybody can use this console at all. Getting one wrong locks everybody out, and the break-glass door is how you get back in."},
    {:provisioning, "How a change reaches the cluster",
     "Whether the console applies a profile itself, or a repository holds the profiles and something else applies them. Both are the deployment's to decide."},
    {:team_defaults, "What a new team starts with",
     "Applied when a group is enabled as a team. Changing them leaves existing teams alone; each team's own values are on the Teams page."},
    {:releases, "Where people's machines get releases",
     "The plane names it in the version policy it signs, so a machine on a closed network updates without reaching GitHub. Every release is still checked against the release key."},
    {:client_defaults, "What people's own machines talk to",
     "The organisation's defaults for a person's local sessions, below their own settings: provider, URL and models, and where a key comes from, in your words; a key only if you choose to hand one to everybody. And what those sessions may not go past, above everything a person sets."},
    {:sessions, "What a new session runs with",
     "Defaults for work started after the change. Running sessions keep what they were given."},
    {:artifacts, "What people may publish",
     "Pages and files people and agents publish for the organisation or a profile's people, served from a host of their own that can reach nothing else. Each team's storage quota is on its Limits tab."},
    {:fleet, "What the plane remembers of its pods",
     "A record of each profile's pods and sessions, a row a minute, that its page draws: how many ran at once, how full the pods were and how long people waited. No person, session or team is in it."},
    {:feedback, "What people tell you",
     "Feedback a person sends from the app, general or about a session they were in, which the console's Feedback page lists for their team's administrators and the platform's."},
    {:notifications, "What people are told away from the app",
     "Whether the plane reaches a person's browser while the app is closed, through the push service that browser uses, and whether it posts to chat channels. Both reach hosts outside the deployment."},
    {:assistant, "What the plane may ask a model",
     "A model of the plane's own, off by default, asked only for the purposes switched on here and handed only what the plane already holds, never a session's words. " <>
       "The spend is on the deployment's key, TROUPE_ASSISTANT_KEY, and every call is kept. The first purpose reads a month's spend for Overview's Ask the plane."},
    {:sign_in, "Where people sign in",
     "The identity provider, on its own screen: saved behind a check against what the provider publishes, undone with reset, and never a lock-out because the break-glass door does not need a provider."},
    {:deployment, "What this plane was deployed with",
     "Read-only here on purpose: the audience, the base URL and the deployment's own tokens. A console that could change them is a console that could shut itself. Change them in the deployment and roll it."}
  ]

  @doc """
  What a new team starts with, string-keyed for `Identity.enable_team/2`.

  From the platform's settings rather than from the schema's defaults, and here rather
  than in `Admin` because more than one thing enables teams now: an administrator on the
  Teams screen, and the SCIM connector when its switch is on. A team should start the
  same way whichever of them made it.
  """
  @spec team_defaults() :: %{String.t() => term()}
  def team_defaults do
    %{
      "budget_micros" => get("default_budget_micros"),
      "budget_period" => to_string(get("default_budget_period")),
      "idle_timeout_seconds" => get("default_idle_timeout_seconds"),
      "erase_after_days" => get("default_erase_after_days")
    }
  end

  @doc "The panels of the Settings page: a key, a heading and the sentence under it."
  @spec groups() :: [{atom(), String.t(), String.t()}]
  def groups, do: @groups

  @doc "Every setting this plane has, in the order they are shown."
  @spec definitions() :: [Setting.t()]
  def definitions, do: @settings

  @doc "One setting's definition, or `nil`."
  @spec definition(String.t()) :: Setting.t() | nil
  def definition(key), do: Map.get(@by_key, key)

  @doc """
  A setting's value, typed.

  The stored override if there is one, otherwise what the plane was deployed with,
  otherwise the fallback this release ships. Callers use this instead of
  `Application.get_env/3` — that is the whole point, and a caller still reading the
  environment directly is a setting the console cannot actually change.
  """
  @spec get(String.t()) :: term()
  def get(key) do
    case Map.fetch(@by_key, key) do
      :error -> nil
      {:ok, setting} -> value_of(setting, stored())
    end
  end

  @doc """
  Every setting with its value and where that value came from.

  A secret's value is never in the answer; `set` says whether there is one. This is what
  the console's Settings page renders and what `admin.settings.list` returns, so the
  console and a model reading over MCP are looking at exactly the same thing.
  """
  @spec all() :: [map()]
  def all do
    overrides = stored()
    Enum.map(@settings, &describe(&1, overrides))
  end

  defp describe(%Setting{} = setting, overrides) do
    stored_value = if setting.editable, do: Map.get(overrides, setting.key)
    value = value_of(setting, overrides)

    base = %{
      key: setting.key,
      group: setting.group,
      type: setting.type,
      label: setting.label,
      unit: setting.unit,
      choices: choices(setting),
      # As strings, because that is what a form option and a JSON schema hold. The
      # registry keeps them as atoms so that parsing one never has to make an atom out
      # of something a caller sent.
      values: setting.values && Enum.map(setting.values, &to_string/1),
      summary: setting.summary,
      consequence: setting.consequence,
      effect: setting.effect,
      effect_description: effect_description(setting.effect),
      editable: setting.editable,
      secret: setting.secret,
      set: not is_nil(value) and value != "",
      source: source(setting, stored_value, value),
      deployed: display(setting, deployed(setting))
    }

    base =
      if setting.type == :enforced, do: Map.put(base, :enforceable, enforceable()), else: base

    base = if setting.shown_when, do: Map.put(base, :shown_when, setting.shown_when), else: base

    if setting.secret, do: base, else: Map.put(base, :value, display(setting, value))
  end

  @doc """
  How a setting is named and read: its label, the unit a person reads and types it in, and
  a choice's values with their words. What every answer that names a setting carries, so a
  surface heads a row with the label and asks in the unit without a table of its own.
  """
  @spec naming(String.t()) :: %{
          label: String.t() | nil,
          unit: atom() | nil,
          choices: [map()] | nil
        }
  def naming(key) do
    case Map.fetch(@by_key, key) do
      :error -> %{label: nil, unit: nil, choices: nil}
      {:ok, setting} -> %{label: setting.label, unit: setting.unit, choices: choices(setting)}
    end
  end

  defp choices(%Setting{choices: nil}), do: nil

  defp choices(%Setting{choices: choices}) do
    Enum.map(choices, fn {value, label} -> %{value: to_string(value), label: label} end)
  end

  # The keys an enforced set may hold, with what enforcing each means and the type its
  # value takes, as `Troupe.Protocol.Organisation` lists them. A console builds its fields
  # from this rather than from a list of its own, so a key the protocol adds reaches every
  # console with nothing else changed, and no console offers a key the plane would refuse.
  defp enforceable do
    Enum.map(Organisation.keys(), fn key ->
      kind = Organisation.kind(key)

      %{key: key, meaning: Organisation.meaning(kind)}
      |> Map.merge(enforce_kind(kind))
      |> Map.merge(enforce_type(Organisation.type(key)))
    end)
  end

  defp enforce_kind({:order, values}), do: %{kind: "order", order: values}
  defp enforce_kind(kind), do: %{kind: Atom.to_string(kind)}

  defp enforce_type({:enum, values}), do: %{type: "enum", values: values}
  defp enforce_type({:integer, min}), do: %{type: "integer", min: min}
  defp enforce_type(type), do: %{type: Atom.to_string(type)}

  # Where the value in force came from, which a stored row that no longer parses is not:
  # the plane runs on the deployment's value then, and "changed here" would name a row
  # nothing reads. `daily`, stored before it stopped being a budget period, was one.
  defp source(setting, stored_value, value) when is_binary(stored_value) do
    case parse(setting, stored_value) do
      {:ok, _parsed} -> :stored
      {:error, _reason} -> source(setting, nil, value)
    end
  end

  defp source(_setting, _stored, nil), do: :unset
  defp source(_setting, _stored, _value), do: :deployed

  # What the effect atom means, in a sentence a person reads next to the field.
  @spec effect_description(atom()) :: String.t()
  defp effect_description(:immediate), do: "Takes effect on the next request."
  defp effect_description(:next_team), do: "Applies to teams enabled after the change."
  defp effect_description(:next_session), do: "Applies to sessions started after the change."
  defp effect_description(:restart), do: "Set at deploy time; changing it needs a rollout."

  @doc """
  Change a setting.

  Refuses anything that is not a setting, anything the deployment owns, and any value that
  does not parse as the declared type — the parse is the validation, and it happens here
  rather than at read time so a bad value is refused by the person who typed it rather than
  discovered by whatever reads it next.

  An empty value that the setting's parser accepts is `reset/2`: nothing is stored, because
  an empty override and no override would mean the same thing and only one of them lets the
  deployment's value show through. Where the parser refuses an empty value, it is refused.
  """
  @spec put(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :unknown_setting | :not_editable | {:invalid, String.t()}}
  def put(key, value, actor) do
    with {:ok, setting} <- editable(key),
         {:ok, parsed} <- parse(setting, value) do
      # The channel is kept as it is read: what was typed, trimmed, and blank is none.
      value = if key == "organisation_channel", do: parsed, else: value

      if resets?(value), do: reset(key, actor), else: store(setting, parsed, value, actor)
    end
  end

  @doc "Whether `put/3` with this value is a `reset/2`: the empty string, and nothing else."
  @spec resets?(term()) :: boolean()
  def resets?(value), do: value == ""

  defp store(setting, parsed, value, actor) do
    key = setting.key

    %Stored{}
    |> Stored.changeset(%{key: key, value: text(value), updated_by: actor})
    |> Repo.insert!(
      on_conflict: {:replace, [:value, :updated_by, :updated_at]},
      conflict_target: :key
    )

    invalidate()
    {:ok, %{key: key, value: parsed, effect: effect_description(setting.effect)}}
  end

  @doc "Drop a stored value, so the setting goes back to what the plane was deployed with."
  @spec reset(String.t(), String.t()) :: {:ok, map()} | {:error, :unknown_setting | :not_editable}
  def reset(key, _actor) do
    with {:ok, setting} <- editable(key) do
      Repo.delete_all(from(s in Stored, where: s.key == ^key))
      invalidate()

      {:ok,
       %{key: key, value: value_of(setting, %{}), effect: effect_description(setting.effect)}}
    end
  end

  @doc """
  The channel whose toolkit lies under every profile's own, or `nil` for none.

  Read from the database past the cache, and a read that fails raises: an unanswered read
  must never look like "no organisation layer" and compose a bundle without it.
  """
  @spec organisation_channel() :: String.t() | nil
  def organisation_channel do
    case Repo.one(from(s in Stored, where: s.key == "organisation_channel", select: s.value)) do
      channel when is_binary(channel) and channel != "" -> channel
      _none -> nil
    end
  end

  @doc """
  What the *deployment* said, ignoring any stored override.

  The ladder's bottom rung, and the one nothing inside the console can move: a plane's
  deployed value is its floor whatever an operator does afterwards.
  """
  @spec deployed_value(String.t()) :: term()
  def deployed_value(key) do
    case Map.fetch(@by_key, key) do
      :error -> nil
      {:ok, setting} -> deployed(setting)
    end
  end

  @doc """
  What a platform admin stored for a key, or `nil` where they stored nothing.

  Distinct from `get/1`, which answers what the plane *runs on*: this says whether
  anybody has had an opinion, which is what an effective-value view has to show.
  """
  @spec stored_value(String.t()) :: term()
  def stored_value(key) do
    with {:ok, %Setting{editable: true} = setting} <- Map.fetch(@by_key, key),
         raw when is_binary(raw) <- Map.get(stored(), key),
         {:ok, parsed} <- parse(setting, raw) do
      parsed
    else
      _none -> nil
    end
  end

  defp editable(key) do
    case Map.fetch(@by_key, key) do
      :error -> {:error, :unknown_setting}
      {:ok, %Setting{editable: false}} -> {:error, :not_editable}
      {:ok, setting} -> {:ok, setting}
    end
  end

  # -- values -----------------------------------------------------------------

  # A setting the deployment owns has no stored value, whatever the table holds. A row
  # left from when it was editable — `provisioning_mode` was, until Decision 736 — would
  # otherwise go on overriding the deployment with nothing in the console able to reset it.
  defp value_of(%Setting{editable: false} = setting, _overrides), do: deployed(setting)

  defp value_of(%Setting{} = setting, overrides) do
    case Map.get(overrides, setting.key) do
      nil ->
        deployed(setting)

      raw ->
        # A stored value that no longer parses — the type of a setting changed under it —
        # is not a crash and not a silent nil: the deployment's value is what a plane runs
        # on when it cannot read its own override.
        case parse(setting, raw) do
          {:ok, parsed} -> parsed
          {:error, _reason} -> deployed(setting)
        end
    end
  end

  defp deployed(%Setting{app_key: nil} = setting), do: setting.fallback

  defp deployed(%Setting{app_key: key} = setting) when is_atom(key) do
    presence(Application.get_env(:troupe_plane, key), setting.fallback)
  end

  # `:oidc` and `:breakglass` are keyword lists, which `get_in/2` reads with plain atom
  # keys. A plane with neither configured at all is a laptop, and `[]` answers `nil`.
  defp deployed(%Setting{app_key: [root | path]} = setting) do
    :troupe_plane
    |> Application.get_env(root, [])
    |> get_in(path)
    |> presence(setting.fallback)
  end

  defp presence(nil, fallback), do: fallback
  defp presence("", fallback), do: fallback
  defp presence(value, _fallback), do: value

  # What a reader sees. Atoms are rendered as their own text so `:direct` reads `direct`
  # rather than as an Elixir term nobody outside this codebase would recognise.
  defp display(%Setting{secret: true}, value), do: if(is_nil(value), do: nil, else: "set")
  defp display(_setting, nil), do: nil

  defp display(_setting, value) when is_atom(value) and not is_boolean(value),
    do: to_string(value)

  # An enforced set reads as the JSON it is typed as, which is what a form holds.
  defp display(%Setting{type: :enforced}, value) when is_map(value), do: Jason.encode!(value)

  defp display(_setting, value), do: value

  # Stored as text: an object as its JSON.
  defp text(value) when is_map(value), do: Jason.encode!(value)
  defp text(value), do: to_string(value)

  # Everything is parsed from text: that is how it is stored, and how a form and a JSON-RPC
  # caller both send it. An enforced set may arrive as the object itself.
  defp parse(%Setting{type: :enforced}, value) when is_map(value), do: enforced(value)

  defp parse(%Setting{} = setting, value) when not is_binary(value) do
    parse(setting, to_string(value))
  end

  # An address a machine downloads from, so a URL it can fetch: http or https, with a host.
  defp parse(%Setting{key: "client_release_url"}, value) do
    case URI.parse(String.trim(value)) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, uri |> URI.to_string() |> String.trim_trailing("/")}

      _other ->
        if String.trim(value) == "", do: {:ok, ""}, else: {:error, {:invalid, not_a_url()}}
    end
  end

  # Where the plane's model is: held to exactly what a trigger's `notify_url` is at save, by
  # the same check, which `Notify.request/2` makes again at every call. Blank is the
  # provider's own address.
  defp parse(%Setting{key: "assistant_base_url"}, value) do
    url = value |> String.trim() |> String.trim_trailing("/")

    case Notify.validate(url) do
      :ok -> {:ok, url}
      {:error, reason} -> {:error, {:invalid, "the address " <> reason}}
    end
  end

  # A number of days, or off: 0, `off` or nothing, which is what both retention periods
  # ship as. A negative one is not a period.
  defp parse(%Setting{unit: :days_or_off}, value) do
    text = value |> String.trim() |> String.downcase()

    case {text, Integer.parse(text)} do
      {off, _parsed} when off in ["", "off"] -> {:ok, 0}
      {_text, {days, ""}} when days >= 0 -> {:ok, days}
      _other -> {:error, {:invalid, "must be a whole number of days, or 0 or off to keep everything"}}
    end
  end

  # A period of days that ends: a record of the pods kept for ever grows for ever.
  defp parse(%Setting{key: "fleet_history_days"}, value) do
    case Integer.parse(String.trim(value)) do
      {days, ""} when days in 1..366 -> {:ok, days}
      _other -> {:error, {:invalid, "must be a whole number of days from 1 to 366"}}
    end
  end

  # Hours, at least one and at most a week: a throwaway session that outlived a week was not
  # thrown away, and one erased within the hour would be gone before its answer was read.
  defp parse(%Setting{unit: :hours}, value) do
    case Integer.parse(String.trim(value)) do
      {hours, ""} when hours in 1..168 -> {:ok, hours}
      _other -> {:error, {:invalid, "must be a whole number of hours from 1 to 168"}}
    end
  end

  # A channel a person publishes to: one the plane composes is made from this one.
  defp parse(%Setting{key: "organisation_channel"}, value) do
    channel = String.trim(value)

    if Effective.reserved?(channel),
      do: {:error, {:invalid, "names the bundle the plane composes for one profile"}},
      else: {:ok, channel}
  end

  defp parse(%Setting{type: :string}, value), do: {:ok, value}

  # Blank is nothing enforced. Every key must be one `Troupe.Protocol.Organisation` lists,
  # with a value of its type, or nothing is stored and every reason is said.
  defp parse(%Setting{type: :enforced}, value) do
    case String.trim(value) do
      "" ->
        {:ok, %{}}

      text ->
        case Jason.decode(text) do
          {:ok, set} ->
            enforced(set)

          {:error, _invalid} ->
            {:error, {:invalid, ~s|must be a JSON object, such as {"approvals": "deny"}|}}
        end
    end
  end

  # Matched against the declared atoms rather than converted. `String.to_existing_atom/1`
  # would raise for a value that happens to appear nowhere else in the codebase — which
  # `daily` did — and a settings page that raises on a valid choice is worse than one
  # that refuses an invalid one.
  defp parse(%Setting{type: :enum, values: values}, value) do
    case Enum.find(values, &(to_string(&1) == value)) do
      nil -> {:error, {:invalid, "must be one of: " <> Enum.map_join(values, ", ", &to_string/1)}}
      found -> {:ok, found}
    end
  end

  defp parse(%Setting{type: :integer}, value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> {:ok, number}
      _other -> {:error, {:invalid, "must be a whole number"}}
    end
  end

  # Words, however somebody separates them. Stored as typed and read as a list, so a
  # form and a JSON-RPC caller both send a string and every reader gets the same shape
  # the deployment's `TROUPE_OIDC_SCOPES` was parsed into.
  defp parse(%Setting{type: :list}, value) do
    case String.split(value, ~r/[,\s]+/, trim: true) do
      [] -> {:error, {:invalid, "must name at least one"}}
      words -> {:ok, words}
    end
  end

  defp parse(%Setting{type: :boolean}, value) do
    case String.downcase(String.trim(value)) do
      yes when yes in ~w(true yes on 1) -> {:ok, true}
      no when no in ~w(false no off 0) -> {:ok, false}
      _other -> {:error, {:invalid, "must be true or false"}}
    end
  end

  defp not_a_url, do: "must be an http or https URL, such as https://example.test/downloads"

  defp enforced(set) do
    case Organisation.check(set) do
      {:ok, set} -> {:ok, set}
      {:error, reasons} -> {:error, {:invalid, Enum.join(reasons, "; ")}}
    end
  end

  # -- the stored half, and the five seconds it is remembered for --------------

  @doc "Forget what is cached on this node. The writer calls it; a test may."
  @spec invalidate() :: :ok
  def invalidate do
    :ets.delete(@table, :stored)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp stored do
    case lookup() do
      {:ok, overrides} -> overrides
      :error -> remember(from_database())
    end
  end

  defp from_database do
    Repo.all(from(s in Stored, select: {s.key, s.value})) |> Map.new()
  rescue
    # A plane answering `/healthz` before its database is reachable, or a unit test with
    # no repo: the deployment's values are a complete answer on their own.
    _error -> %{}
  catch
    # A database that goes away *during* the query rather than refusing it: a connection
    # whose owner exits takes its caller down with an exit, and an exit is not an
    # exception, so the clause above never sees it. Without this, a request reading a
    # setting at the moment a connection dies answers 500 — from a plane that had the
    # complete answer in its own configuration all along.
    :exit, _reason -> %{}
  end

  defp lookup do
    case :ets.lookup(@table, :stored) do
      [{:stored, overrides, expires_at}] when expires_at > 0 ->
        if expires_at > now(), do: {:ok, overrides}, else: :error

      _miss ->
        :error
    end
  rescue
    ArgumentError -> :error
  end

  defp remember(overrides) do
    :ets.insert(@table, {:stored, overrides, now() + @ttl_seconds})
    overrides
  rescue
    # No table means nothing is running this process — a mix task, a test that starts no
    # application. Reading the database every time is the correct behaviour there.
    ArgumentError -> overrides
  end

  defp now, do: System.system_time(:second)

  # -- the process that owns the table ----------------------------------------

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_opts) do
    Process.set_label("troupe plane settings")
    _table = :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{}}
  end
end
