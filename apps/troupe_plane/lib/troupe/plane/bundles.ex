defmodule Troupe.Plane.Bundles do
  @moduledoc """
  Config bundles: versioned, immutable, and assigned to profiles by channel.

  A profile follows a *channel*, and a channel has versions. Publishing a new version
  pushes `config.updated` to every pod of every profile on that channel; the pods fetch
  it by hash over `bundle.fetch`, check the hash, and apply it **to new sessions only**.
  A running session stays on the version recorded in its `session_created`, because a
  session whose agent definitions changed underneath it would be a different session
  halfway through.

  Retiring a version is one way that promise ends. A session pinned to a retired version
  cannot be started again on it, and its next activation moves it to the channel's
  current version and says so with a durable `config_upgraded` event. The other is its
  owner raising it to the current version (`session.bundle.raise`), which lands the same
  way, at its next wake or as its pod starts its tree again in place. Those are the only
  ways a session's configuration ever changes, and each is in the log.

  ## What a bundle is checked against

  The document's own rules live in `Troupe.Protocol.Bundle`, where the worker re-checks
  what it fetched with the same code. The one rule only the plane can apply is the
  cluster's: an MCP server's host must be one `TroupePolicy` lets a pod reach, because a
  server the pod cannot resolve is a bundle that looks published and does nothing.

  ## The bundle is where MCP servers are declared

  The `WorkerProfile` has an `mcpServers` field, and the plane is its writer: on every
  publish and retire the profiles on the channel are rewritten from what the channel now
  publishes, so the operator sees the hosts for egress and the Secret each server's
  token lives in. The Secret is `troupe-mcp-<server>`, key `token`, in the worker
  namespace, by convention rather than by configuration, so an admin reading a bundle
  knows which Secret to create without asking.
  """

  import Ecto.Query

  alias Troupe.Plane.Bundles.Effective
  alias Troupe.Plane.{ClusterPolicy, Fleet, Provision, Reach, Repo}
  alias Troupe.Plane.Control.Router
  alias Troupe.Plane.Fleet.{Bundle, BundleHold, Extends}
  alias Troupe.Plane.Identity.Entitlement
  alias Troupe.Protocol.{AgentCheck, AgentRule}
  alias Troupe.Protocol.Bundle, as: Document

  require Logger

  # The agents `troupe_core` ships in `priv/agents/`, every one of them. A bundle may
  # replace one only by saying so: a bundle that shadowed `reviewer` by accident would be a
  # bundle nobody meant to publish. The names are read from those files when this module is
  # compiled, which the plane can do from the umbrella's source without depending on core
  # at run time, so a definition added there is guarded here without anybody remembering
  # to list it. A build that finds none stops, rather than guarding nothing.
  @builtin_dir Path.expand("../../../../troupe_core/priv/agents", __DIR__)
  @external_resource @builtin_dir
  @builtin_files Path.wildcard(Path.join(@builtin_dir, "*.md"))
  for file <- @builtin_files, do: @external_resource(file)
  @builtin_agents @builtin_files |> Enum.map(&Path.basename(&1, ".md")) |> Enum.sort()

  if @builtin_agents == [] do
    raise CompileError, description: "no built-in agent definitions in #{@builtin_dir}"
  end

  # Their files as shipped, for the console's builder to copy from: a new agent is better
  # started from one that works than from a blank page.
  @builtin_definitions Map.new(@builtin_files, &{Path.basename(&1, ".md"), File.read!(&1)})

  # Each built-in's mode as its file declares it, read with the parser the pod reads it
  # with, so the primaries offered here are the ones a pod's `primaries/1` has and the two
  # cannot disagree: a function agent (`answer`, `librarian`), which the harness starts for
  # its one job, is no session's agent on either side.
  @builtin_modes (for {name, text} <- @builtin_definitions, into: %{} do
                    {:ok, parsed} = Troupe.Protocol.AgentDefinition.parse(name, text)
                    {name, parsed.mode}
                  end)

  @builtin_primaries for name <- @builtin_agents, @builtin_modes[name] == :primary, do: name
  @builtin_functions for name <- @builtin_agents, @builtin_modes[name] == :function, do: name

  @type projection :: %{String.t() => map()}

  @doc "The agent names a bundle may not replace without `override: true`."
  @spec builtin_agents() :: [String.t()]
  def builtin_agents, do: @builtin_agents

  @doc "Each agent Troupe ships, by name, with its file's text."
  @spec builtin_definitions() :: %{String.t() => String.t()}
  def builtin_definitions, do: @builtin_definitions

  @doc """
  The primaries a session may start as when the bundle defines none of its own: the
  built-ins whose file says `mode: primary`.
  """
  @spec builtin_primaries() :: [String.t()]
  def builtin_primaries, do: @builtin_primaries

  @doc "The built-ins the harness starts for a job of their own (`mode: function`)."
  @spec builtin_functions() :: [String.t()]
  def builtin_functions, do: @builtin_functions

  @doc """
  Check a document the way publishing will.

  The errors are sentences, one per thing wrong, so an admin fixes them in one pass;
  the egress check asks the cluster policy through `Troupe.Plane.ClusterPolicy`.
  """
  @spec validate(map(), [Document.option()]) ::
          {:ok, Document.t()} | {:error, {:invalid_bundle, [String.t()]}}
  def validate(content, extra \\ []) do
    options = [egress_allowed?: &ClusterPolicy.egress_allowed?/1, builtin_agents: @builtin_agents]

    case Document.validate(content, options ++ extra) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, messages} -> {:error, {:invalid_bundle, messages}}
    end
  end

  @doc """
  Check a draft the way publishing will: `validate/1`, and each agent's definition by the
  rules the daemon checks a person's and a repository's with (`Troupe.Protocol.AgentCheck`,
  #594), so a definition `agents.put` would refuse is refused here in the same words, one
  sentence per error, `agent <name>: <what is wrong>`. What only a session's harness can
  know (its model's provider, an MCP server's tools) is a warning there and here alike. A
  skill's `agents` may name only the draft's own agents and the ones Troupe ships.

  Only a draft is held to it. A version already published is checked by `validate/1`
  alone wherever it is read again (composed into a child's bundle, compared with a draft),
  so one an older plane published still runs.
  """
  @spec check(map()) :: {:ok, Document.t()} | {:error, {:invalid_bundle, [String.t()]}}
  def check(content) do
    with {:ok, parsed} <- validate(content, known_agents: @builtin_agents) do
      case Enum.flat_map(parsed.agents, &agent_errors/1) do
        [] -> {:ok, parsed}
        messages -> {:error, {:invalid_bundle, messages}}
      end
    end
  end

  @doc """
  One agent's definition checked as a bundle's agent is: what the console's agent builder
  asks as it is typed, field by field, before the bundle is checked whole.
  """
  @spec check_agent(String.t() | nil, String.t()) :: AgentCheck.result()
  def check_agent(name, definition), do: AgentCheck.check(definition, name: name)

  defp agent_errors(%{name: name, definition: definition}) do
    for finding <- check_agent(name, definition).errors,
        do: "agent #{name}: #{finding.message}"
  end

  @doc """
  Publish a new version of a channel.

  The version number is the channel's next, assigned here rather than by the caller: two
  admins publishing at once should produce two versions, not a conflict about what to
  call one of them. Options: `:by`, the publisher; `:announce`, whether to tell the pods
  (default true); `:project`, whether to rewrite the profiles' `mcpServers` (default
  true).

  Refused for what `check/1` refuses, and, without Cilium, for an MCP server the pods
  of a profile on the channel could not reach (`Troupe.Plane.Reach`). `unheld: true` refuses it too, as `{:error, {:held, hold}}`, where a repository holds the
  channel (`hold/1`): what a person's publish asks, decided under the channel's lock so a
  GitOps pass taking the channel at the same moment is either before it or after it.
  `release: true` instead lets the hold go with the publish, for a plane that no longer
  reads the resources.
  """
  @spec publish(String.t(), map(), keyword()) :: {:ok, Bundle.t()} | {:error, term()}
  def publish(channel, content, opts \\ []) do
    written =
      locked(channel, fn ->
        hold = hold(channel)

        cond do
          hold && Keyword.get(opts, :unheld, false) ->
            {:error, {:held, hold}}

          hold && Keyword.get(opts, :release, false) ->
            Repo.delete!(hold)
            insert(channel, content, opts)

          true ->
            insert(channel, content, opts)
        end
      end)

    with {:ok, bundle} <- written, do: {:ok, published(bundle, channel, opts)}
  end

  # The version row, checked and numbered. Under the channel's lock, so the number and,
  # for the GitOps pass, the hold are decided against what no other writer is changing.
  defp insert(channel, content, opts) do
    with {:ok, parsed} <- check(content),
         :ok <- Reach.bundle(channel, parsed) do
      %Bundle{}
      |> Bundle.changeset(%{
        channel: channel,
        version: max(next_version(channel), Keyword.get(opts, :above, 0) + 1),
        hash: Bundle.hash(content),
        content: content,
        summary: Document.summary(parsed),
        published_at: DateTime.utc_now(),
        published_by: Keyword.get(opts, :by, "system"),
        resource_generation: Keyword.get(opts, :resource_generation),
        source_revision: Keyword.get(opts, :source_revision)
      })
      |> Repo.insert()
    end
  end

  # One writer at a time per channel, across every replica: a transaction holding an
  # advisory lock named for the channel. `fun` answers `{:ok, value}` or `{:error, reason}`,
  # and an error undoes whatever it wrote.
  defp locked(channel, fun) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["bundle:" <> channel])

      case fun.() do
        {:ok, value} -> value
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # -- a channel a repository holds -------------------------------------------

  @doc "The hold on a channel a `ConfigBundle` resource names, or `nil` for one published by hand."
  @spec hold(String.t()) :: BundleHold.t() | nil
  def hold(channel), do: Repo.get(BundleHold, channel)

  @doc "Whether a repository holds the channel, so a person's publish to it is refused."
  @spec held?(String.t()) :: boolean()
  def held?(channel), do: not is_nil(hold(channel))

  @doc "Every channel a repository holds, by channel."
  @spec holds() :: %{String.t() => BundleHold.t()}
  def holds, do: Map.new(Repo.all(BundleHold), &{&1.channel, &1})

  @doc """
  Make a channel say what a repository's resource says, for the GitOps pass.

  The content's hash is compared with the hash the hold last published, never with the
  channel's current version: a version an administrator retired would otherwise be
  published again at the next pass. So:

    * the hold's hash: `{:unchanged, hold}`, with its generation and revision brought up to
      date, or `{:retired, hold, current}` where its version has since been retired, which
      publishes nothing until the content changes;
    * no hold, and the content is the channel's current version: `{:adopted, bundle}`, a
      hold on that version and no new one;
    * otherwise `{:published, bundle}`, the channel's next version by `system:gitops`,
      with the generation and revision on it, refused as `publish/3` refuses.

  `meta` is `%{resource_generation, source_revision, resolved_from}`, `resolved_from` the
  ConfigMaps a skill's files were read from, `[]` when left out.
  """
  @spec follow(String.t(), map(), map()) ::
          {:ok,
           {:unchanged, BundleHold.t()}
           | {:retired, BundleHold.t(), Bundle.t() | nil}
           | {:adopted, Bundle.t()}
           | {:published, Bundle.t()}}
          | {:error, term()}
  def follow(channel, content, meta) do
    meta = Map.put_new(meta, :resolved_from, [])
    hash = Bundle.hash(content)

    taken =
      locked(channel, fn ->
        hold = hold(channel)

        cond do
          hold && hold.hash == hash -> kept(channel, hold, meta)
          is_nil(hold) && match?(%Bundle{hash: ^hash}, current(channel)) -> adopted(channel, meta)
          true -> published_by_repository(channel, content, hold, meta)
        end
      end)

    case taken do
      {:ok, {:published, bundle}} ->
        {:ok, {:published, published(bundle, channel, by: "system:gitops")}}

      other ->
        other
    end
  end

  defp kept(channel, hold, meta) do
    hold =
      if {hold.resource_generation, hold.source_revision, hold.resolved_from} ==
           {meta.resource_generation, meta.source_revision, meta.resolved_from},
         do: hold,
         else: hold |> BundleHold.changeset(meta) |> Repo.update!()

    case get(channel, hold.version) do
      %Bundle{retired_at: nil} -> {:ok, {:unchanged, hold}}
      _retired -> {:ok, {:retired, hold, current(channel)}}
    end
  end

  defp adopted(channel, meta) do
    bundle = current(channel)
    hold_on(nil, channel, bundle, meta)
    {:ok, {:adopted, bundle}}
  end

  defp published_by_repository(channel, content, hold, meta) do
    opts = [
      by: "system:gitops",
      resource_generation: meta.resource_generation,
      source_revision: meta.source_revision
    ]

    with {:ok, bundle} <- insert(channel, content, opts) do
      hold_on(hold, channel, bundle, meta)
      {:ok, {:published, bundle}}
    end
  end

  defp hold_on(hold, channel, bundle, meta) do
    (hold || %BundleHold{channel: channel})
    |> BundleHold.changeset(Map.merge(meta, %{hash: bundle.hash, version: bundle.version}))
    |> Repo.insert_or_update!()
  end

  @doc """
  Let a channel go when its resource has: the hold goes, and nothing else. No version is
  retired and the current one stays current, so a session pinned to any of them notices
  nothing; the channel is published by hand again from here.
  """
  @spec release(BundleHold.t()) :: :ok
  def release(%BundleHold{channel: channel}) do
    {:ok, :ok} =
      locked(channel, fn ->
        Repo.delete_all(from(h in BundleHold, where: h.channel == ^channel))
        {:ok, :ok}
      end)

    :ok
  end

  defp next_version(channel), do: highest_version([channel]) + 1

  defp highest_version(channels) do
    Repo.one(from(b in Bundle, where: b.channel in ^channels, select: coalesce(max(b.version), 0)))
  end

  defp actor(opts), do: %{subject: Keyword.get(opts, :by, "system")}

  # A row that was written is a version that exists: the pods on the channel are told,
  # and the profiles follow, unless the caller asked for either to be left alone.
  defp published(bundle, channel, opts) do
    if Keyword.get(opts, :announce, true), do: announce(bundle)
    reprojected(bundle, channel, opts)
  end

  # After a publish or a retire, the profiles' `mcpServers` say what the channel now
  # publishes — unless the caller asked for the projection to be left alone.
  defp reprojected(bundle, channel, opts) do
    if Keyword.get(opts, :project, true),
      do: project_mcp_servers(channel, actor(opts), Keyword.take(opts, [:announce]))

    bundle
  end

  @doc "The version a new session on this channel gets, or `nil` if nothing is published."
  @spec current(String.t()) :: Bundle.t() | nil
  def current(channel) do
    Repo.one(
      from(b in Bundle,
        where: b.channel == ^channel and is_nil(b.retired_at),
        order_by: [desc: b.version],
        limit: 1
      )
    )
  end

  @doc """
  The base instruction the current version of a channel says (`instructions.base`, which may
  be empty), or `nil`. Read by a select, so that `initialize` does not load a whole document.
  """
  @spec base_instructions(String.t()) :: String.t() | nil
  def base_instructions(channel) do
    Repo.one(
      from(b in Bundle,
        where: b.channel == ^channel and is_nil(b.retired_at),
        order_by: [desc: b.version],
        limit: 1,
        select: fragment("?->'instructions'->>'base'", b.content)
      )
    )
  end

  @doc "One version of a channel, retired or not."
  @spec get(String.t(), integer() | String.t()) :: Bundle.t() | nil
  def get(channel, version), do: Repo.get_by(Bundle, channel: channel, version: version)

  @doc """
  The bundle with this hash, which is how a worker asks for one.

  The same document published on two channels has one hash and two rows; `:channel`
  says which to prefer, so the answer's channel and version are the asking pod's own
  when they can be. Either row's content is the right content.
  """
  @spec by_hash(String.t(), keyword()) :: Bundle.t() | nil
  def by_hash(hash, opts \\ []) do
    preferred = Keyword.get(opts, :channel)
    rows = Repo.all(from(b in Bundle, where: b.hash == ^hash, order_by: [desc: b.published_at]))

    Enum.find(rows, &(&1.channel == preferred)) || List.first(rows)
  end

  @doc "Every version of a channel, newest first."
  @spec list(String.t()) :: [Bundle.t()]
  def list(channel) do
    Repo.all(from(b in Bundle, where: b.channel == ^channel, order_by: [desc: b.version]))
  end

  @doc """
  Retire a version, so nothing new starts on it.

  Sessions already running on it are untouched: retiring is about what may be *started*,
  and interrupting a running session to change its configuration is the thing versions
  exist to prevent. The profiles' `mcpServers` are recomputed from whatever is current
  afterwards, which may be nothing.
  """
  @spec retire(String.t(), integer(), keyword()) :: {:ok, Bundle.t()} | {:error, term()}
  def retire(channel, version, opts \\ []) do
    case get(channel, version) do
      nil ->
        {:error, :not_found}

      bundle ->
        changeset = Bundle.changeset(bundle, %{retired_at: DateTime.utc_now()})

        with {:ok, retired} <- Repo.update(changeset) do
          {:ok, reprojected(retired, channel, opts)}
        end
    end
  end

  @doc """
  What a session activating on `channel` should run, given what it is pinned to.

  `{:keep, version}` when the pinned version is still live, and `{:upgrade, from, to}`
  when it is not — which the worker turns into a durable `config_upgraded` event, so the
  model is told its configuration changed rather than quietly behaving differently.
  """
  @spec resolve(String.t(), integer() | nil) ::
          {:keep, Bundle.t()}
          | {:upgrade, integer() | nil, Bundle.t()}
          | {:error, :none_published}
  def resolve(channel, pinned) do
    case {pinned && get(channel, pinned), current(channel)} do
      {nil, nil} -> {:error, :none_published}
      {nil, current} -> {:upgrade, pinned, current}
      {%Bundle{retired_at: nil} = bundle, _current} -> {:keep, bundle}
      {%Bundle{version: from}, nil} -> nothing_left(channel, from)
      {%Bundle{version: from}, current} -> {:upgrade, from, current}
    end
  end

  defp nothing_left(channel, from) do
    Logger.warning("troupe plane: #{channel} v#{from} is retired and nothing has replaced it")
    {:error, :none_published}
  end

  @doc """
  Tell every pod on this channel that there is a new version.

  A notification rather than a request: a pod that is busy, restarting or briefly
  unreachable is told again by its own connection, at enrolment and at the heartbeat
  that reports it behind (`owed/2`), and a publish that blocked on the slowest pod in
  the fleet would make publishing a risk.

  The push names the version and its hash; the pod fetches the document over
  `bundle.fetch` and verifies it against the hash before applying it. `mcp_servers`
  still rides along for one release, so a worker from before `bundle.fetch` keeps
  applying the one thing it ever read from a bundle; it goes when no such worker can be
  running.
  """
  @spec announce(Bundle.t()) :: :ok
  def announce(%Bundle{} = bundle) do
    params = announcement(bundle)

    bundle.channel
    |> profiles_on()
    |> Enum.each(&Router.broadcast(&1, "config.updated", params))
  end

  @doc "What `config.updated` carries for a version: the one shape, whoever sends it."
  @spec announcement(Bundle.t()) :: map()
  def announcement(%Bundle{} = bundle) do
    %{
      "channel" => bundle.channel,
      "version" => bundle.version,
      "bundle_hash" => bundle.hash,
      "mcp_servers" => Map.get(bundle.content, "mcp_servers", [])
    }
  end

  @doc """
  The version a pod on `channel` that reports `hash` is owed, or `nil` when it is current.

  A pod runs the MCP servers and tool lists of the version it last made current, pod-wide,
  and only an announcement moves them. One that was not connected at the publish never
  heard it, and one that restarted serves whatever its volume's index named; both report
  a hash that is not the channel's current one, and the plane, which alone knows the
  current version, owes them the announcement they missed. A pod on a version the channel
  has since retired is owed the current one for the same reason: nothing new starts on
  what it serves. A channel with nothing published, or no channel, owes nothing.
  """
  @spec owed(String.t() | nil, String.t() | nil) :: Bundle.t() | nil
  def owed(nil, _hash), do: nil

  def owed(channel, hash) do
    case current(channel) do
      %Bundle{hash: ^hash} -> nil
      bundle -> bundle
    end
  end

  @doc "Profiles following a channel, from the fleet's own record of what each one runs."
  @spec profiles_on(String.t()) :: [String.t()]
  def profiles_on(channel), do: Fleet.profiles_on_channel(channel)

  @doc """
  Which pods are reporting which bundle hash.

  The mismatch is the interesting part: a pod still reporting the previous hash ten
  seconds after a publish is a pod that has not applied it, and that surfaces as a
  condition rather than being discovered when a session behaves oddly.

  A pod reporting a *newer* version of the same channel than the one asked about is not
  behind. That is what a pod looks like after the newest version was retired: it keeps
  every version it has materialised and serves the current one from its own directory,
  so it is listed as `ahead` and counts as adopted.
  """
  @spec adoption(String.t(), String.t()) :: map()
  def adoption(profile, hash) do
    workers = Fleet.list_workers(profile)
    expected = by_hash(hash)
    {current, others} = Enum.split_with(workers, &(&1.bundle_hash == hash))
    {ahead, stale} = Enum.split_with(others, &ahead?(&1.bundle_hash, expected))

    %{
      profile: profile,
      expected: hash,
      pods: length(workers),
      current: Enum.map(current, & &1.pod_name),
      ahead: Enum.map(ahead, & &1.pod_name),
      stale: Enum.map(stale, &%{pod: &1.pod_name, reported: &1.bundle_hash}),
      adopted?: stale == [] and workers != []
    }
  end

  defp ahead?(reported, %Bundle{} = expected) when is_binary(reported) do
    case by_hash(reported, channel: expected.channel) do
      %Bundle{channel: channel, version: version} ->
        channel == expected.channel and version > expected.version

      nil ->
        false
    end
  end

  defp ahead?(_reported, _expected), do: false

  # -- what a bundle carries --------------------------------------------------

  @doc """
  A published bundle, parsed.

  The document was checked at publish, so this is a decode rather than a judgement; the
  egress rule is not re-applied, because a policy that tightened since should stop the
  next publish, not make an existing version unreadable. `nil` for a row this code
  cannot read, which is a row an older plane wrote with a malformed server entry.
  """
  @spec contents(Bundle.t()) :: Document.t() | nil
  def contents(%Bundle{content: content}) do
    case Document.validate(content) do
      {:ok, parsed} -> parsed
      {:error, _messages} -> nil
    end
  end

  @doc """
  The primaries a session on this bundle may start as.

  The bundle's own primaries first, then the built-in ones it does not replace: a
  bundle that adds `pr-reviewer` has not taken `build` away, because built-ins sit below
  the bundle in the definition search order.
  """
  @spec primaries(Document.t() | nil) :: [String.t()]
  def primaries(nil), do: @builtin_primaries

  def primaries(%{agents: agents}) do
    own = for %{name: name, parsed: %{mode: :primary}} <- agents, do: name
    own ++ (@builtin_primaries -- own)
  end

  @doc """
  The function agents a session on this bundle has: the bundle's own, then the built-in
  ones whose names it does not take. No session runs one as its agent; the harness starts
  one for its job, so a grant does not narrow them and only the profile's rule removes one.
  """
  @spec functions(Document.t() | nil) :: [String.t()]
  def functions(nil), do: @builtin_functions

  def functions(%{agents: agents}) do
    own = for %{name: name, parsed: %{mode: :function}} <- agents, do: name
    taken = Enum.map(agents, & &1.name)
    own ++ (@builtin_functions -- taken)
  end

  @doc """
  What a session created on `channel` will have, for a client choosing.

  The current version's number and hash, the primaries it may start as, its skills with
  their descriptions, and the names of its MCP servers. A channel with nothing published
  offers the built-ins and nothing else.

  The second argument is the entitlement rows of the grant the caller is using, and
  narrowing happens here so that every caller gets the narrower answer for free: the
  profile listing shows a person what *they* may use, and `agent_for/2` refuses an agent
  their team may not run before a pod or a budget is touched. `[]` — the shape every
  grant has until somebody opens the editor — narrows nothing.

  The third is the profile's own rule on which agents exist on it
  (`Troupe.Protocol.AgentRule`), applied to the bundle's primaries and the built-ins
  before any grant: a grant can only narrow what the profile offers, never reach an
  agent the profile said is not there. `nil` is a profile that says nothing.

  The bundle is untouched. There are no derived bundles and no per-team hashes; the hash
  a session pins is the same hash for every team.
  """
  @spec offering(String.t() | nil, [map()], AgentRule.t() | nil) :: map()
  def offering(channel, entitlements \\ [], rule \\ nil)

  def offering(nil, entitlements, rule), do: offering_of(nil, nil, entitlements, rule)

  def offering(channel, entitlements, rule) do
    case current(channel) do
      nil -> offering_of(channel, nil, entitlements, rule)
      bundle -> offering_of(channel, bundle, entitlements, rule)
    end
  end

  @doc """
  What `version` of `channel` gives a session, composed as `offering/3` composes the
  current one: the profile's rule, then the grant. A session is pinned to the version it
  was created on, so what it may run is that version's and not whatever was published
  since; a retired version's content is kept, so the version is read retired or not.
  `nil`, or a version the channel has no row for, is the current one.
  """
  @spec offering_at(String.t() | nil, integer() | nil, [map()], AgentRule.t() | nil) :: map()
  def offering_at(channel, version, entitlements \\ [], rule \\ nil)

  def offering_at(channel, nil, entitlements, rule), do: offering(channel, entitlements, rule)
  def offering_at(nil, _version, entitlements, rule), do: offering(nil, entitlements, rule)

  def offering_at(channel, version, entitlements, rule) do
    case get(channel, version) do
      nil -> offering(channel, entitlements, rule)
      bundle -> offering_of(channel, bundle, entitlements, rule)
    end
  end

  defp offering_of(channel, nil, entitlements, rule) do
    %{
      channel: channel,
      bundle_version: nil,
      bundle_hash: nil,
      agents: @builtin_primaries |> AgentRule.keep(rule) |> narrow(entitlements, "agent"),
      functions: AgentRule.keep(@builtin_functions, rule),
      skills: [],
      mcp_servers: [],
      acp_agents: []
    }
  end

  defp offering_of(channel, bundle, entitlements, rule) do
    parsed = contents(bundle)
    skills = for skill <- skills_of(parsed), do: %{name: skill.name, description: skill.description}

    %{
      channel: channel,
      bundle_version: bundle.version,
      bundle_hash: bundle.hash,
      agents: parsed |> primaries() |> AgentRule.keep(rule) |> narrow(entitlements, "agent"),
      functions: parsed |> functions() |> AgentRule.keep(rule),
      skills: narrow_by(skills, & &1.name, entitlements, "skill"),
      mcp_servers: narrow(for(server <- servers_of(parsed), do: server.name), entitlements, "mcp_server"),
      acp_agents: narrow(for(agent <- acp_agents_of(parsed), do: agent.name), entitlements, "acp_agent")
    }
  end

  defp narrow(names, entitlements, kind) do
    Entitlement.resolve(names, Entitlement.of_kind(entitlements, kind))
  end

  defp narrow_by(items, name_of, entitlements, kind) do
    kept = items |> Enum.map(name_of) |> narrow(entitlements, kind) |> MapSet.new()
    Enum.filter(items, &MapSet.member?(kept, name_of.(&1)))
  end

  @doc """
  The entitlement set as `session_created` and `session.activate` carry it.

  Names rather than rows: what the log has to answer, years later, is *what was this
  session allowed to see* — and a reader of that answer should not have to know what the
  bundle said that day, nor re-run the allow-and-deny rules to find out.
  """
  @spec entitlement_set(map()) :: map()
  def entitlement_set(%{agents: agents, skills: skills, mcp_servers: servers} = offering) do
    %{
      "agents" => agents,
      "skills" => Enum.map(skills, & &1.name),
      "mcp_servers" => servers,
      "acp_agents" => Map.get(offering, :acp_agents, [])
    }
  end

  defp skills_of(nil), do: []
  defp skills_of(%{skills: skills}), do: skills

  defp servers_of(nil), do: []
  defp servers_of(%{mcp_servers: servers}), do: servers

  # `Map.get`, because a schema-0 bundle has no such key and a plane upgraded under one
  # keeps working — which is the same reason every other accessor here is forgiving.
  defp acp_agents_of(nil), do: []
  defp acp_agents_of(parsed), do: Map.get(parsed, :acp_agents, [])

  @doc """
  A bundle in the shape a panel renders: each agent with its mode, description and
  skills; each skill with its files; each MCP server with the Secret an admin must
  create for it.
  """
  @spec describe(Bundle.t()) :: map() | nil
  def describe(%Bundle{} = bundle) do
    case contents(bundle) do
      nil ->
        nil

      parsed ->
        %{
          schema: parsed.schema,
          agents:
            Enum.map(parsed.agents, fn agent ->
              %{
                name: agent.name,
                mode: agent.parsed.mode,
                description: agent.parsed.description,
                skills: agent.parsed.skills
              }
            end),
          skills:
            Enum.map(parsed.skills, fn skill ->
              %{
                name: skill.name,
                description: skill.description,
                agents: Map.get(skill, :agents),
                files: skill.files |> Map.keys() |> Enum.sort(),
                assets:
                  Enum.sort(for {path, bytes} <- Map.get(skill, :assets, %{}), do: %{path: path, bytes: byte_size(bytes)})
              }
            end),
          mcp_servers:
            Enum.map(parsed.mcp_servers, fn server ->
              %{
                name: server.name,
                url: server.url,
                credential_ref: server.credential_ref,
                header: server.header,
                permission: server.permission,
                tools: server.tools,
                secret: server.credential_ref && secret_name(server.name)
              }
            end)
        }
    end
  end

  # -- the profiles' mcpServers -----------------------------------------------

  @doc """
  Rewrite `mcpServers` on every profile following `channel` from what it now publishes.

  The plane is the only writer of that field, and it is a projection of the current
  bundle rather than a second place to declare a server: the operator reads it for
  egress and for the Secret to inject, and a profile whose list disagreed with its
  bundle would be a profile whose pods could not reach what their sessions were told
  they had. Each profile's row is updated and re-provisioned through the same path
  `profile.put` uses; a cluster that cannot be reached leaves the resource stale until
  the next write, which is reported rather than failing the publish.
  """
  #
  # A profile that extends another and names no channel of its own follows its parent's,
  # and has its servers from its parent: it is written again with the profile it extends,
  # as is every profile below one whose servers changed, since what they have in effect
  # includes them.
  #
  # A profile whose bundle the plane composes, from this channel and others in its chain,
  # follows a channel of its own rather than this one: it is written again as it now
  # resolves, which composes its bundle again and publishes it where it changed, so its
  # pods hear of a publish to any channel in its chain as of one to their own.
  @spec project_mcp_servers(String.t(), map(), keyword()) :: projection()
  def project_mcp_servers(channel, actor, opts \\ []) do
    followed =
      for name <- profiles_on(channel),
          profile = Fleet.get_profile(name),
          own_channel?(profile),
          reduce: %{} do
        projected ->
          projected
          |> Map.put(name, project_profile(profile, actor, opts))
          |> Map.merge(project_below(name, actor, opts))
      end

    for name <- composed_on(channel), not Map.has_key?(followed, name), into: followed do
      {name, projected(name, Extends.refresh(name, opts), actor)}
    end
  end

  @doc """
  The profiles whose composed bundle has `channel` among its layers, those with the
  shortest chain first.
  """
  @spec composed_on(String.t()) :: [String.t()]
  def composed_on(channel) do
    for profile <- Fleet.list_profiles(),
        Effective.reserved?(profile.config_bundle_channel),
        {:ok, resolved} <- [Extends.resolve(profile.name)],
        channel in Effective.channels(resolved.bundle.layers) do
      {length(resolved.chain), profile.name}
    end
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
  end

  @doc """
  Every profile whose pods load what `channel` publishes: those that follow it, and those
  whose composed bundle has it among its layers. Whose pods a publish has to be reachable
  from, and whose grants it can take something from.
  """
  @spec followers(String.t()) :: [String.t()]
  def followers(channel), do: Enum.uniq(profiles_on(channel) ++ composed_on(channel))

  @doc """
  Every profile's toolkit composed again, those with the shortest chain first, after what
  lies under all of them changed. Answers each profile's state, as a publish does.
  """
  @spec refresh_all(map(), keyword()) :: %{String.t() => map()}
  def refresh_all(actor, opts \\ []) do
    Fleet.list_profiles()
    |> Enum.map(&{chain_length(&1.name), &1.name})
    |> Enum.sort()
    |> Map.new(fn {_length, name} -> {name, projected(name, Extends.refresh(name, opts), actor)} end)
  end

  defp chain_length(name) do
    case Extends.chain(name) do
      {:ok, chain} -> length(chain)
      {:error, _reason} -> 0
    end
  end

  @doc """
  Publish a profile's composed bundle on its own channel where it differs from what that
  channel has now, and tell its pods unless `announce: false`. Nothing for a profile on a
  channel of the chain's, nor where nothing in the chain is published. `{:error, messages}`
  for a composition that does not validate, which is logged and leaves its pods on the
  version they have.
  """
  @spec publish_effective(Fleet.Profile.t() | String.t(), keyword()) ::
          {:ok, Bundle.t()} | :unchanged | :none | {:error, term()}
  def publish_effective(name, opts \\ [])

  def publish_effective(name, opts) when is_binary(name) do
    case Fleet.get_profile(name) do
      nil -> :none
      profile -> publish_effective(profile, opts)
    end
  end

  def publish_effective(%Fleet.Profile{} = profile, opts) do
    channel = profile.config_bundle_channel

    with true <- Effective.reserved?(channel),
         {:ok, %{bundle: %{content: %{} = content, hash: hash, layers: layers}}} <-
           Extends.resolve(profile.name) do
      if match?(%Bundle{hash: ^hash}, current(channel)),
        do: :unchanged,
        else: publish_composed(profile.name, channel, content, above(layers, opts))
    else
      false -> :none
      {:ok, _nothing_published} -> :none
      {:error, reason} -> {:error, reason}
    end
  end

  # A profile that moves to a composed channel takes its pinned sessions from another
  # channel's numbers, and an update is offered for a higher one only: its version is above
  # every one of the channels it is made from.
  defp above(layers, opts),
    do: Keyword.put(opts, :above, highest_version(Effective.channels(layers)))

  defp publish_composed(name, channel, content, opts) do
    case publish(channel, content, Keyword.merge(opts, project: false, by: "plane")) do
      {:ok, bundle} ->
        {:ok, bundle}

      {:error, reason} ->
        Logger.warning(
          "troupe plane: #{name}'s bundle in effect was not published: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp own_channel?(%{extends: nil}), do: true

  defp own_channel?(%{own: own}),
    do: get_in(own || %{}, ["spec", "configBundleChannel"]) not in [nil, ""]

  # The channel's servers composed again with the ones the profile wrote itself, never laid
  # over them: a publish that overwrote the list would take a profile's own servers away.
  defp project_profile(profile, actor, opts) do
    projected(profile.name, Extends.refresh(profile.name, opts), actor)
  end

  defp project_below(name, actor, opts) do
    for child <- Extends.descendants(name), into: %{} do
      {child, projected(child, Extends.rewrite(child, opts), actor)}
    end
  end

  defp projected(name, written, actor) do
    with {:ok, updated} <- written,
         {:ok, state} <- Provision.apply(updated, actor) do
      state
    else
      {:error, reason} ->
        Logger.warning("troupe plane: #{name}'s mcpServers are stale: #{inspect(reason)}")
        %{state: :not_applied, reason: inspect(reason)}
    end
  end

  @doc """
  The `mcpServers` a profile following `channel` should carry now, from the channel's
  current bundle, in the resource's own shape. Empty where nothing is published.

  What the projection above writes, and what a GitOps plane writes onto a profile a
  repository holds (Decision 736): there the bundle is still the servers' one source, and
  a repository's manifest does not name them.
  """
  @spec mcp_servers(String.t() | nil) :: [map()]
  def mcp_servers(nil), do: []
  def mcp_servers(channel), do: channel |> current() |> mcp_servers_spec()

  # The spec entries the operator reads (`Troupe.WorkerProfile.MCPServer`). A server
  # with no credential has no `secretRef` and no `credentialRef` — it is still listed,
  # because egress is decided from this list too.
  defp mcp_servers_spec(nil), do: []
  defp mcp_servers_spec(%Bundle{} = bundle), do: mcp_servers_of(bundle.content)

  @doc """
  The `mcpServers` a resource carries for a bundle's document, in the resource's shape:
  what a profile on its channel is written with, and what a profile whose bundle the plane
  composes (`Troupe.Plane.Bundles.Effective`) is written with from the composed document.
  Empty for a document this code cannot read.
  """
  @spec mcp_servers_of(map()) :: [map()]
  def mcp_servers_of(content) do
    case Document.validate(content) do
      {:error, _messages} ->
        []

      {:ok, parsed} ->
        parsed
        |> Document.mcp_server_configs()
        |> Enum.map(fn server ->
          %{"name" => server["name"], "url" => server["url"]}
          |> put_unless_nil("header", server["header"])
          |> put_unless_nil("timeoutMs", server["timeout_ms"])
          |> put_credential(server["name"], server["credential_mode"], server["credential_ref"])
          |> put_unless_nil("actingFor", server["acting_for"])
        end)
    end
  end

  # The profile's own identity (Decision 747): no Secret and no reference, only the mode,
  # which tells the operator to say so when the profile has no identity for the server.
  # Who the profile is there is its own `mcpIdentities`, never a projection of the plane's.
  defp put_credential(entry, _name, "client_credentials", _ref),
    do: Map.put(entry, "credentialMode", "client_credentials")

  defp put_credential(entry, _name, _mode, nil), do: entry

  # A person-mode server has no Secret and no environment variable: its value is in the
  # key manager under the person, and neither the plane nor the operator can read it. So
  # the projection carries the *slot* and says which mode it is, and the operator has
  # nothing to mount. Writing a `secretRef` here for a server nobody configured a Secret
  # for is how a pod would fail to start over a credential it was never meant to hold.
  defp put_credential(entry, _name, "person", slot) do
    entry
    |> Map.put("credentialMode", "person")
    |> Map.put("credentialSlot", slot)
  end

  defp put_credential(entry, name, _profile_mode, ref) do
    entry
    |> Map.put("credentialRef", ref)
    |> Map.put("secretRef", %{"name" => secret_name(name), "key" => "token"})
  end

  defp put_unless_nil(map, _key, nil), do: map
  defp put_unless_nil(map, key, value), do: Map.put(map, key, value)

  @doc "The Secret a server's token lives in, in the worker namespace."
  @spec secret_name(String.t()) :: String.t()
  def secret_name(server), do: "troupe-mcp-" <> server
end
