defmodule Troupe.Plane.Fleet.Profile do
  @moduledoc """
  What the plane remembers about a `WorkerProfile` it wrote, or in GitOps mode read.

  A cache of desired state so placement can answer "how many sessions fit" without
  asking Kubernetes on every create. The custom resource is the source of truth and the
  operator reads only that; this row is written whenever the plane writes the resource,
  and in GitOps mode whenever the plane reads a new version of it (Decision 736).

  Three of these fields are an administrator's and the rest are derived. `size_class`
  says how demanding a session is here, `max_sessions` how far this may grow — in
  sessions at once, not workers — and `warm_workers` whether to keep one up when nothing
  is running. `replicas`, `sessions_per_pod` and the resource and storage numbers in
  `spec` follow from the class and from what is actually running, and the plane writes
  them the way it already writes `spec.teams`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Troupe.Plane.Fleet.{Provisioner, SizeClass}
  alias Troupe.Plane.GitHub
  alias Troupe.Protocol.{AgentRule, Effort, PermissionRule, ProviderTypes, Sensitive, Words}

  @primary_key {:name, :string, autogenerate: false}
  @derive {Phoenix.Param, key: :name}

  schema "profiles" do
    field :replicas, :integer, default: 1
    field :sessions_per_pod, :integer, default: 4

    # What an administrator actually answers.
    field :size_class, :string, default: "standard"
    # `nil` is no ceiling, bounded by the team's money. A ceiling is a decision somebody
    # makes, and a default would be a refusal nobody chose.
    field :max_sessions, :integer
    # What the profile's sessions may spend in a calendar month in UTC, in millionths,
    # beside the person's, the team's and the platform's ceilings. `nil` is none.
    field :budget_micros, :integer
    field :warm_workers, :integer, default: 0
    # When the last session here stopped being active, so scale-to-zero waits rather
    # than removing a worker the instant somebody's session goes dormant.
    field :idle_since, :utc_datetime_usec
    # Which substrate the workers come from. An administrator's answer, and the only field
    # here that decides what guarantees a session on this profile gets — which is why what
    # those guarantees *are* is asked of the provisioner rather than stored beside this.
    field :provisioner, :string, default: "kubernetes"
    field :config_bundle_channel, :string, default: "stable"
    field :image, :string
    field :workers_domain, :string
    field :spec, :map, default: %{}
    # In GitOps mode, the generation of the `WorkerProfile` this row was last read from,
    # and `nil` for a row no resource has been read into (Decision 736). A row with one
    # goes when its resource does; a row without one is reported and kept.
    field :resource_generation, :integer
    # The one profile this one extends, and what this one's administrator wrote, as they
    # wrote it. With a parent, the columns above and `spec` are the profile in effect: the
    # parent's with `own` laid over it (`Troupe.Plane.Fleet.Extends`), which is what every
    # reader of the row and the resource gets. Both `nil` for a profile that extends none.
    field :extends, :string
    field :own, :map
    # The MCP servers a profile that extends nothing was written with itself, apart from
    # its bundle's: `spec.mcpServers` is the two composed, as its pods load them. `nil` for
    # a row from before there was the column (`Troupe.Plane.Fleet.Extends.written/1`).
    field :own_servers, {:array, :map}

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  # The one list of casts both changesets share, so a field added to the row cannot be
  # writable by an administrator and silently dropped when the row is read from a resource.
  @fields [
    :name,
    :replicas,
    :sessions_per_pod,
    :size_class,
    :max_sessions,
    :budget_micros,
    :warm_workers,
    :idle_since,
    :provisioner,
    :config_bundle_channel,
    :image,
    :workers_domain,
    :spec,
    :extends,
    :own,
    :own_servers
  ]

  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(profile, attrs) do
    profile
    |> cast(attrs, @fields)
    |> validate()
    |> derive_from_class()
  end

  @doc """
  A row as a `WorkerProfile` in the cluster says it is, in GitOps mode (Decision 736).

  `changeset/2` and the generation it was read at, which only this may write: a caller of
  the admin API that sent one would be marking a row as following a resource it never
  came from. The class is read off the resource's own `sessionsPerPod`, which a resource
  may only give as a class's number, so deriving the number from it again changes nothing.
  """
  @spec cluster_changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def cluster_changeset(profile, attrs) do
    profile
    |> cast(attrs, [:resource_generation | @fields])
    # The parent and what the manifest wrote are the resource's to say, as `spec.extends`
    # and its spec: a row read from one that names none has no parent, whatever it had in
    # direct mode.
    |> put_change(:extends, attrs[:extends])
    |> put_change(:own, attrs[:own])
    # A manifest's `mcpServers` are the plane's to write, so a row a repository holds that
    # extends nothing wrote none of its own. Left unsaid, a server its channel's bundle
    # dropped would be taken for one the profile wrote.
    |> put_change(:own_servers, if(attrs[:extends], do: nil, else: []))
    |> validate()
    |> derive_from_class()
  end

  defp validate(changeset) do
    changeset
    |> validate_required([:name])
    |> validate_number(:sessions_per_pod, greater_than: 0)
    |> validate_inclusion(:size_class, SizeClass.names())
    |> validate_inclusion(:provisioner, Provisioner.names())
    |> validate_number(:max_sessions, greater_than: 0)
    |> validate_number(:budget_micros, greater_than: 0)
    |> validate_number(:warm_workers, greater_than_or_equal_to: 0, less_than_or_equal_to: 10)
    |> validate_change(:spec, &spec_switches/2)
    |> check_constraint(:provisioner, name: :profiles_provisioner)
  end

  # `repositoryOverridesBundle` lets a repository's agents and skills replace the bundle's,
  # and the built-ins, of the same name on this profile's pods, where otherwise theirs win
  # and the working copy's are skipped and listed; it is read as on only when it is
  # `true`. A string `"true"` would read as off, so it is refused rather than saved: a
  # profile whose admin believes they turned something on must not quietly have it off.
  # The resource's schema refuses one too, and this is the check for a profile that is
  # never one, on hosts.
  #
  # `personalTools` says whether a person may offer a session on the profile's pods their
  # own signed-in tools, which the pods refuse with a sentence when it forbids them:
  # `allow`, the default, or `forbid`. Anything else is refused for the same reason: a pod
  # reads only `forbid` as forbidding, and a `"Forbid"` saved would leave the pods taking
  # what the admin believes they refuse.
  defp spec_switches(:spec, spec) when is_map(spec) do
    overrides =
      case Map.fetch(spec, "repositoryOverridesBundle") do
        {:ok, value} when not is_boolean(value) ->
          [spec: "repositoryOverridesBundle must be true or false, not #{inspect(value)}"]

        _absent_or_boolean ->
          []
      end

    personal =
      case Map.fetch(spec, "personalTools") do
        {:ok, value} when value not in ["allow", "forbid"] ->
          [spec: "personalTools must be allow or forbid, not #{inspect(value)}"]

        _absent_or_known ->
          []
      end

    # `github.permissions` is what the profile's sessions' fix-loop token may do on GitHub,
    # in GitHub's own names. A name or a level it may not grant is refused rather than
    # dropped: a profile saved with `contents: Write` would push nothing, and one with
    # `administration: write` would be asking for what no session is given.
    github = Enum.map(GitHub.spec_problems(Map.get(spec, "github")), &{:spec, &1})

    # `memoryProposals: false` has the profile's sessions propose nothing to a team's or the
    # organisation's memory. A string `"false"` would leave them proposing, so it is refused.
    proposals =
      case Map.fetch(spec, "memoryProposals") do
        {:ok, value} when not is_boolean(value) ->
          [spec: "memoryProposals must be true or false, not #{inspect(value)}"]

        _absent_or_boolean ->
          []
      end

    # `refuseStaleWrites: false` has the agent's file tools write over a file changed since
    # it read it. A string `"false"` would leave them refusing, so it is refused too.
    stale =
      case Map.fetch(spec, "refuseStaleWrites") do
        {:ok, value} when not is_boolean(value) ->
          [spec: "refuseStaleWrites must be true or false, not #{inspect(value)}"]

        _absent_or_boolean ->
          []
      end

    # `sensitive` says which calls make a session on the pods sensitive and which a
    # sensitive one is refused: rules the pods read as they read `permissions`, so one they
    # could not read is refused, and `markedBy` without `deny` is refused with what to add.
    sensitive = Enum.map(Sensitive.problems(Map.get(spec, "sensitive")), &{:spec, &1})

    overrides ++
      personal ++
      proposals ++
      stale ++
      github ++
      llm_problems(Map.get(spec, "llm")) ++
      rule_problems(Map.get(spec, "permissions")) ++
      sensitive ++ agents_problems(Map.get(spec, "agents"))
  end

  defp spec_switches(:spec, _spec), do: []

  # `agents` says which agents exist on the profile's pods, built-ins included: `allow`
  # and `deny` lists of names, read by the plane's offering and by every pod. One the pods
  # could not read, or that names an agent in both lists, is refused with the reader's
  # sentence rather than saved and read one way here and another there. A name no bundle
  # has today is kept: a bundle may gain it.
  defp agents_problems(nil), do: []
  defp agents_problems(rule), do: Enum.map(AgentRule.problems(rule), &{:spec, &1})

  # `permissions` are per-tool rules every session on the profile's pods obeys, read as a
  # person's config reads them: one the pods could not read would be a rule an
  # administrator believes holds and does not, so it is refused with the reader's sentence.
  defp rule_problems(nil), do: []

  defp rule_problems(rules) do
    case PermissionRule.check_set(rules) do
      {:ok, _set} -> []
      {:error, reasons} -> Enum.map(reasons, &{:spec, &1})
    end
  end

  # `llm.provider` is one of the provider types, the list the clients offer, which the
  # resource's schema declares in the same words, so a profile that is never a resource,
  # on hosts, is refused where a resource would be.
  #
  # And every other `llm` field needs `llm.endpoint`. The operator hands the pods the
  # `llm` settings only with an endpoint, so without one a provider, a model or a key
  # would be a setting that silently does nothing while the pods run on the built-in
  # model settings. It is refused instead, naming the fields, as the resource's schema
  # refuses it.
  @llm_fields ~w(provider model smallModel secretRef prices maxTokens maxEffort)

  defp llm_problems(llm) when is_map(llm),
    do: llm_type(llm["provider"]) ++ llm_max_tokens(llm) ++ llm_max_effort(llm) ++ llm_endpoint(llm)

  defp llm_problems(_llm), do: []

  # `llm.maxTokens` is a number of tokens a pod's every model call asks no more than: a
  # "16000" or a 0 would be a cap the pods could not read, which the resource's schema
  # refuses too.
  defp llm_max_tokens(llm) do
    case Map.fetch(llm, "maxTokens") do
      {:ok, value} when not (is_integer(value) and value > 0) and not is_nil(value) ->
        [spec: "llm.maxTokens must be a whole number of tokens above 0, not #{inspect(value)}"]

      _absent_or_positive ->
        []
    end
  end

  # `llm.maxEffort` is one of the effort words, which the resource's schema holds it to too.
  defp llm_max_effort(llm) do
    words = Effort.words()

    case Map.fetch(llm, "maxEffort") do
      {:ok, value} when not is_nil(value) ->
        if value in words,
          do: [],
          else: [spec: "llm.maxEffort must be one of #{Enum.join(words, ", ")}"]

      _absent ->
        []
    end
  end

  defp llm_type(nil), do: []

  defp llm_type(provider) do
    if provider in ProviderTypes.names() do
      []
    else
      names = Enum.join(ProviderTypes.names(), ", ")
      [spec: "llm.provider must be one of #{names}, not #{inspect(provider)}"]
    end
  end

  defp llm_endpoint(llm) do
    set = for field <- @llm_fields, llm[field] not in [nil, "", %{}, []], do: "llm." <> field

    if set == [] or llm["endpoint"] not in [nil, ""] do
      []
    else
      {verb, pronoun} = if length(set) == 1, do: {"is", "it"}, else: {"are", "them"}

      [
        spec:
          "#{Words.and_list(set)} #{verb} set without llm.endpoint, and the pods are given the llm " <>
            "settings only with an endpoint: without one they would run on Troupe's built-in " <>
            "model settings instead. Set llm.endpoint, or take #{pronoun} out"
      ]
    end
  end

  @doc "The `llm` fields a profile may set only beside `llm.endpoint`, as the resource names them."
  @spec llm_fields() :: [String.t()]
  def llm_fields, do: @llm_fields

  # The class is the answer, so the fields it decides are written from it rather than
  # taken from the caller. A profile whose `sessionsPerPod` disagreed with its class
  # would be a profile with two opinions about the same number, and the one an
  # administrator could see would be the wrong one.
  defp derive_from_class(changeset) do
    class = get_field(changeset, :size_class)

    if SizeClass.valid?(class) do
      put_change(changeset, :sessions_per_pod, SizeClass.sessions_per_pod(class))
    else
      changeset
    end
  end
end
