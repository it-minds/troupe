defmodule Troupe.Config do
  @moduledoc """
  Resolved settings for one session.

  Layered lowest to highest: built-in defaults, the organisation's defaults
  (`Troupe.Config.Org`), the user's `config.yaml`, the project's `.troupe/config.yaml`,
  the project's git-ignored `.troupe/config.local.yaml`, environment variables, explicit
  options from the CLI or the client API, then what the organisation enforces, which
  nothing below goes past (Decision 869). Maps
  merge by key (RFC 7396): a project file that adds one provider keeps the user's
  others, `null` removes what a lower layer set, and a list replaces. Every key, its
  type and which files may set it are in `Troupe.Config.Schema`; how the files are read
  and merged is `Troupe.Config.Layers`.

  A file is read strictly. One that is not YAML, has a value of the wrong type or an
  enum value nobody knows, uses two spellings of one setting, or was written for a newer
  Troupe refuses the load (`Troupe.Config.Error`), naming the file, the key and the fix.
  An unknown key, an old spelling, and a key a project's file may not set warn, and the
  load goes on.

  Any string value may reference the environment as `{env:VAR}`, which is how a key
  reaches Troupe without being written into a file:

      api_key: "{env:MY_GATEWAY_KEY}"

  A variable that is not set refuses the provider or MCP server that uses it, naming
  the variable, and anywhere else refuses the load. Nothing unset is ever sent upstream,
  as an empty string or as the placeholder.

  ## Providers, on a laptop

  A pod is handed one provider and one key by its profile. A laptop has whatever the
  person has: a `providers:` block naming gateways by name, each with its own type, URL,
  key and the models it serves; and a cached model catalog that says what each model's
  window and price are. A model is then addressed as `<provider>/<model>`, and
  `target/2` is what turns that into the URL, key and wire id one request needs. An
  opencode installation's providers are not read here: they are copied into
  `providers:` once, when a person asks (`Troupe.Config.ModelSettings.import_opencode/1`,
  Decision 828).

      providers:
        gateway:
          type: anthropic
          base_url: https://gw.example/anthropic/v1
          api_key: "{env:GW_TOKEN}"
          auth: bearer
          models:
            claude-opus-5: {id: eu.anthropic.claude-opus-5, context: 400000, max_output: 64000}
      models:
        default: gateway/claude-opus-5
        cheap: gateway/claude-haiku-4-5
        windows: {some-bare-model: 128000}
  """

  alias Troupe.Config.{Error, Explain, Issue, Layers, Migrate, Org, Permissions, Schema, Trust}
  alias Troupe.LLM.Catalog
  alias Troupe.LLM.Catalog.Store
  alias Troupe.LLM.{Endpoint, ProviderType}
  alias Troupe.MCP.{OAuth, Server}
  alias Troupe.Protocol.{Allowance, Effort, Words}

  require Logger

  # A flat record of every setting a session reads, on purpose: a config file's key is a
  # field's name, and a nested shape here would be a second vocabulary for the same thing.
  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct provider: "anthropic",
            model: "claude-sonnet-5",
            small_model: nil,
            # The premium tier an orchestrating agent may ask for. Unset means the
            # default model, so a provider with no premium tier still works.
            expensive_model: nil,
            base_url: nil,
            api_key: nil,
            # How the session-wide key is presented: each provider's own scheme, or
            # `Authorization: Bearer` for a gateway that fronts a provider's API but not
            # its authentication.
            auth: :api_key,
            # Why the session-wide provider may not be used, when a `{env:VAR}` its key or
            # URL reads is not set. A request to it fails with this rather than going out.
            refused: nil,
            # Named providers, addressable as `<name>/<model>`. From `providers:` in a
            # config file.
            providers: %{},
            # Context windows declared by hand for bare model ids.
            windows: %{},
            # `models.prices`, as written: dollars per million tokens by model, for what
            # the catalog does not price (Decision 689). `price/2` reads it.
            prices: %{},
            # What each provider last said about its models, from the cache file. Never
            # fetched here: loading a config must not depend on a provider answering.
            catalog: %{},
            max_tokens: Allowance.max_tokens(),
            # The highest reasoning effort one model call asks for; `max` holds nothing.
            max_effort: "max",
            context_window: 200_000,
            compact_at: 0.75,
            # How long one model call may take, and how long a stream may go quiet.
            llm_timeout_ms: 300_000,
            # How long one may take to send its first byte: a host that says nothing is
            # given up on sooner than a model that is thinking.
            llm_first_byte_ms: 60_000,
            max_turns: Allowance.max_turns(),
            max_input_tokens: Allowance.max_input_tokens(),
            max_output_tokens: Allowance.max_output_tokens(),
            wall_clock_ms: Allowance.wall_clock_ms(),
            max_depth: Allowance.max_depth(),
            # When a `budget_warning` is published: the fraction of any limit — turns,
            # tokens, wall clock, context window — an agent has spent (Decision 655).
            # `full_send` lifts every limit for the session, warnings included.
            budget_warn_at: 0.8,
            full_send: false,
            # Whether a spent budget is a question for the person attached (Decision 660) or
            # a stop. `false` where the budget is a contract — the plane's terms set it so.
            budget_asks: true,
            # A tool that keeps failing (Decision 687): after this many failures of one tool
            # in a row the model is told to stop and reconsider, and after the second the
            # turn stops and the person attached is asked whether it goes on. Budgets lifted
            # or not. `0` turns that step off.
            tool_failures_note_at: 5,
            tool_failures_stop_at: 10,
            shell_timeout_ms: 120_000,
            # Bytes of a tool's result the model is sent; the rest is one `read_output`
            # call away. 32 KiB, from a live bench's numbers (Decision 781).
            tool_output_limit: 32_768,
            # Whether `write_file` and `edit_file` refuse a file that changed since the agent
            # last read or wrote it, answering with what it holds now. On a pod the worker
            # profile's `refuseStaleWrites`.
            refuse_stale_writes: true,
            # The scratchpad's caps (Decision 870): bytes a document, documents a session.
            scratch_max_bytes: 262_144,
            scratch_max_documents: 50,
            watch: false,
            watch_debounce_ms: 300,
            watch_poll_interval_ms: 1_000,
            # Whether a branch an `AI!` or `AI?` comment started runs its writes unasked
            # (Decision 844). Off, each asks, whatever `auto_approve`, an agent or an MCP
            # server says: any process that writes a file can write a comment.
            watch_auto_approve: false,
            # Durable `fs_changed` events for everything that happens in the workspace.
            # Off locally, where the user can see their own files; on in a pod, where a
            # client has no other way to know that `shell` wrote something.
            fs_events: false,
            fs_debounce_ms: 100,
            # Who the LLM gateway should bill and record this session against:
            # `%{owner:, team:}`. Set by the worker when the plane places the session,
            # empty for a local one where there is nobody to bill. Never from a file.
            attribution: %{},
            # Whether a model call names Troupe, its client and its version to the provider
            # (Decision 787), and which client this session is: a word from
            # `Troupe.LLM.Identify.clients/0`, set by whoever starts the session — the
            # connection that created or woke it, the worker on a pod. Never from a file.
            identify: true,
            client: nil,
            # What keeps a kept thinking block valid and the cached prompt readable (issue
            # #465). A system prompt that stays the same all session, with what changes
            # between turns sent with the turn instead, is the default (Decision 863);
            # `per_turn` is the prompt as it was. Anthropic's beta that drops a thinking
            # block whose conversation changed, or asks for the refusal, is set by name.
            thinking_binding: "default",
            system_prompt: "stable",
            # The limits the plane's terms set for a session on a pod, by the budget's
            # name for them (`max_turns`, `wall_clock`): a ceiling the session may not
            # raise itself past when its budget asks. It may also hold `budget_micros`,
            # which the agent stops at. `nil` on a laptop; a map, possibly empty,
            # wherever the worker set the terms. Never from a file.
            terms: nil,
            # The budget's limits the organisation enforces on this machine, by the
            # budget's names for them (`max_turns`, `wall_clock`), each with its
            # `limit` and the `source` that set it: a ceiling the budget question raises a
            # limit no further than, as it does the terms (issue #622). And `max_tokens`,
            # which a model call's thinking is shortened to fit under (issue #644). Set
            # where the organisation's word is held; never from a file or an override.
            ceilings: %{},
            auto_approve: false,
            # Two switches a platform sets and a session may not move. Both arrive with
            # the activation and are re-read at every one, so turning one on reaches
            # every session at its next wake rather than only new ones.
            #
            # `managed_permission_rules_only` — a session may not grant itself a standing
            # permission: `allow_session` is refused and each call goes back to the rule
            # the platform's definition carries. `managed_mcp_servers_only` — a client may
            # not register a tool it hosts at all, so the only MCP servers in play are the
            # profile's.
            managed_permission_rules_only: false,
            managed_mcp_servers_only: false,
            # The worker profile whose pods take no tool a person's own client hosts, by
            # name, or `nil` where a person may offer theirs (Decision 862): a profile's
            # `spec.personalTools: forbid`, which the worker sets from the activation, so a
            # change reaches a session at its next wake. Never from a file.
            personal_tools_forbidden_by: nil,
            # What makes the session sensitive and what a sensitive one is refused,
            # `%{marked_by: rules, deny: rules, profile: name}`, each rule a per-tool rule
            # of the `:sensitive` layer, or `nil` where nothing marks a session. On a pod the
            # worker profile's `spec.sensitive`, as the worker sets it from the activation,
            # and never from a file. On this computer built from the organisation's
            # enforced `sensitive` and the user file's (`Layers`), each rule with its
            # `origin`, `profile` `nil`, and `sharing` the tighter word of the two.
            sensitive: nil,
            # The organisation's memory documents a session reads (`Troupe.PlaneMemory`,
            # #55): the organisation's, a team's and a worker profile's, in that order, as
            # instructions before every other file. On a pod the worker sets the list from
            # the activation; on a person's machine it is read from the daemon's signed copy
            # as the configuration is resolved. Never from a file.
            plane_memory: nil,
            # What happens to an `ask` tool when nobody is attached to answer. `:wait`
            # leaves the request in the log for a person to find; `:deny` answers no at
            # once, which is what an unattended session asks for. There is deliberately
            # no `:auto` here: a session that approves its own shell commands with
            # nobody watching is the thing this refuses to be.
            approvals: :wait,
            # The per-tool rules in force (#658), from every file's `permissions`, each
            # with its layer and file: `Troupe.Config.Permissions` says what they make of
            # a call, and the harness applies that before anything asks.
            permissions: [],
            # The agents a `delegate` to asks the person first, by name: `delegation.ask` in a
            # file (Decision 850). An agent's own definition can ask too, with `delegation:
            # ask`. Empty, the default, and a delegation runs at once.
            delegation_ask: [],
            # What a session does when its tree comes back after a restart. `false` —
            # the default — means it comes back interrupted and makes no model call
            # until someone asks it to carry on, because a crash loop that resumes
            # spends money and re-runs shell commands nobody is watching.
            resume_on_restart: false,
            # `/loop` (Decision 679): how many iterations a loop runs when it is not told,
            # and how many failed iterations in a row stop it. A loop is also bounded by
            # the budget, which asks the person attached before it runs further.
            loop_max_iterations: 10,
            loop_max_failures: 3,
            default_agent: "build",
            # The project brief (`.troupe/memory.md`, Decision 649): whether agents read
            # and write it, whether a client should have the librarian refresh a missing
            # or stale one when a session starts, how much of it goes into a prompt, and
            # how old it may be before it counts as stale.
            memory: true,
            memory_auto_refresh: true,
            memory_max_chars: 6_000,
            memory_max_age_days: 7,
            # The instruction files a repository carries for agents (`AGENTS.md` and its
            # aliases, Decision 706): the characters every scope may take together in a
            # prompt, the nearest kept whole first.
            instructions_max_chars: 16_000,
            # The base instruction every agent carries (`Troupe.Instructions.Harness`):
            # `instructions.base` in a file. `nil` is Troupe's own, `""` is none.
            instructions_base: nil,
            # The workspace's own MCP servers (Decision 654): `mcp:` in a config file,
            # `%{name => %{command, args, env, cd}}` for one on its standard streams or
            # `%{name => %{url}}` for one over HTTP, plus `permission` and `timeout_ms`.
            mcp: %{},
            # Directories outside the workspace the *read* tools may reach (Decision 653):
            # a dependency checkout, a sibling repository. Writes never leave the workspace.
            read_roots: [],
            # Workspaces whose own files may set the keys the schema marks trusted
            # (Decision 686). Read only from the user file.
            trusted_workspaces: [],
            # Where session logs go, with their blobs and the outputs kept from them. `nil`
            # means the platform state directory; an explicit path lets an embedding caller
            # isolate state without touching the environment.
            state_dir: nil,
            # How many hours after it last worked a throwaway session on this computer is
            # erased by the daemon (#1209), 1 to 168.
            throwaway_erase_after_hours: 24,
            # Only meaningful with `provider: "fake"`: a JSON script of scripted
            # answers, which is how a packaged binary is smoke-tested with no model.
            fake_script: nil,
            # The terminal UI's: whether it captures the mouse. The daemon has no opinion.
            mouse: true,
            # The terminal UI's: whether it is in Local only, which it tells the daemon when
            # it connects; the daemon then makes no plane call for its sessions.
            local_only: false,
            # Keys starting with `x-`, which a file may carry for its own tools and Troupe
            # does not read.
            extra: %{},
            # What loading said and went on anyway: unknown keys, old spellings, keys a
            # project's file may not set, refused providers. One line each.
            warnings: []

  @type t :: %__MODULE__{}

  @typedoc "How a key is presented on the wire."
  @type auth :: :api_key | :bearer

  @typedoc """
  A named provider, addressable as `<name>/<model>`. `refused` says why it may not be
  used — a `{env:VAR}` it reads is not set — and a request to it fails with that.
  """
  @type provider :: %{
          required(:type) => :anthropic | :openai | :ollama | :openrouter | :azure_openai | :gemini,
          required(:base_url) => String.t() | nil,
          required(:api_key) => String.t() | nil,
          required(:auth) => auth(),
          required(:models) => %{optional(String.t()) => model()},
          required(:source) => :yaml | :opencode,
          optional(:refused) => String.t() | nil,
          optional(:binds_thinking) => boolean() | nil,
          optional(:api_version) => String.t()
        }

  @typedoc """
  One model a provider declares, keyed by the name Troupe addresses it with. `id` is
  what goes on the wire — a gateway usually renames models — and `context` is the
  window it declares, `nil` when it declares none. `binds_thinking` says whether it binds
  its thinking to the conversation, for a name that hides it (Decision 871), `nil` when
  the entry does not say.
  """
  @type model :: %{
          required(:id) => String.t(),
          required(:context) => pos_integer() | nil,
          required(:max_output) => pos_integer() | nil,
          required(:reasoning_effort) => String.t() | nil,
          optional(:binds_thinking) => boolean() | nil
        }

  @typedoc """
  Everything one request needs to reach the model it names. `api_key` is
  `{:refused, why}` for a provider that may not be used, which the adapter answers with
  an error instead of a request.
  """
  @type target :: %{
          provider: String.t(),
          model: String.t(),
          base_url: String.t() | nil,
          api_key: String.t() | {:refused, String.t()} | nil,
          auth: auth(),
          api_version: String.t() | nil,
          max_output: pos_integer() | nil,
          reasoning_effort: String.t() | nil
        }

  @doc """
  Load configuration for a workspace, logging what loading warned about.

  `overrides` wins over everything and is where CLI flags land. A `nil` workspace is
  the configuration outside any project: the user's file, the environment and the
  fallbacks, which is what a settings screen that is not about one repository shows.
  Raises `Troupe.Config.Error` when a file is refused; `resolve/3` answers instead.
  """
  @spec load(Path.t() | nil, keyword(), keyword()) :: t()
  def load(workspace_root, overrides \\ [], opts \\ []) do
    case resolve(workspace_root, overrides, opts) do
      {:ok, config, _layers} ->
        log_warnings(config)
        config

      {:error, error} ->
        raise error
    end
  end

  @doc """
  Resolve configuration for a workspace, and say how: the config, and the layers it was
  built from — every file read, every value each one gave, and what was ignored.

  Options: `:trust` — `:never` for a session on a pod, which reads no gated key from a
  project's file; `:user_path` — the user file, when not `user_path/0`; `:sources` — where
  the overrides came from, for the layers to say: a map of an override's field to
  `{layer, source}` (`{:cli, "command line"}` for one it does not name), and `:env` to the
  `{layer, owner}` the environment's values are said to be from instead of `env`, as a
  pod's are its worker profile's.
  """
  @spec resolve(Path.t() | nil, keyword(), keyword()) ::
          {:ok, t(), Layers.Result.t()} | {:error, Error.t()}
  def resolve(workspace_root, overrides \\ [], opts \\ []) do
    sources = Map.new(Keyword.get(opts, :sources, %{}))
    layers = workspace_root |> Layers.read(opts) |> env_from(sources[:env])

    with [] <- layers.errors,
         {:ok, config, layers} <- layers |> build() |> apply_overrides(overrides, layers, sources) do
      # What the organisation enforces is above the command line (Decision 869).
      {config, layers} = Org.hold(config, layers)
      # Every file's rules, and a caller's beside them, never instead; the caller's are in
      # the layers too, so what explains the configuration lists them with the files'.
      # A sensitive session's rules here, from the organisation's file and the user's; a
      # pod's are its profile's, which the worker gives as an override.
      config = if overrides[:sensitive], do: config, else: %{config | sensitive: layers.sensitive}
      held = Permissions.hold(layers.rules, config)
      given = List.wrap(overrides[:permissions])
      layers = %{layers | rules: held ++ given}
      config = %{config | permissions: Permissions.in_force(held) ++ given}
      config = apply_catalog(config)
      # The organisation's memory, read once here, so a session runs with what explains it.
      {memory, memory_warnings} = Troupe.PlaneMemory.in_force(config.plane_memory, opts)
      config = %{config | plane_memory: memory.documents}
      layers = %{layers | memory: memory, warnings: layers.warnings ++ memory_warnings}
      {:ok, %{config | warnings: Enum.map(layers.warnings ++ layers.refusals, &Issue.format/1)}, layers}
    else
      [_ | _] = errors -> {:error, %Error{issues: errors}}
      {:error, %Error{}} = error -> error
    end
  end

  @doc "Say, once, what loading warned about."
  @spec log_warnings(t()) :: :ok
  def log_warnings(%__MODULE__{warnings: warnings}) do
    Enum.each(warnings, &Logger.warning("troupe: config: " <> &1))
  end

  @doc "The user's own `config.yaml`, the file every workspace starts from."
  @spec user_path() :: Path.t()
  def user_path, do: Path.join(Troupe.Paths.config_dir(), "config.yaml")

  @doc "A workspace's committed `.troupe/config.yaml`."
  @spec project_path(Path.t()) :: Path.t()
  def project_path(workspace), do: Path.join(Troupe.Paths.project_dir(workspace), "config.yaml")

  @doc "A workspace's git-ignored `.troupe/config.local.yaml`, for one person's settings there."
  @spec local_path(Path.t()) :: Path.t()
  def local_path(workspace), do: Path.join(Troupe.Paths.project_dir(workspace), "config.local.yaml")

  # -- the doors a client uses ----------------------------------------------------

  @doc "`troupe config --explain [KEY] [--json]`: `Troupe.Config.Explain.explain/3`."
  defdelegate explain(workspace, key \\ nil, opts \\ []), to: Explain

  @doc "`troupe config validate [PATH]`: `Troupe.Config.Explain.validate/3`."
  defdelegate validate(workspace, path \\ nil, opts \\ []), to: Explain

  @doc "`troupe config migrate [--write] [PATH]`: `Troupe.Config.Explain.migrate/3`."
  defdelegate migrate(workspace, path \\ nil, opts \\ []), to: Explain

  @doc "`troupe config trust [PATH]`: `Troupe.Config.Trust.trust/2`."
  defdelegate trust(path, opts \\ []), to: Trust

  @doc "`troupe config untrust [PATH]`: `Troupe.Config.Trust.untrust/2`."
  defdelegate untrust(path, opts \\ []), to: Trust

  @doc "`troupe config trust --list`: `Troupe.Config.Trust.list/1`."
  defdelegate list_trusted(opts \\ []), to: Trust, as: :list

  @doc "`troupe models --json`: `Troupe.Config.Models.json/2`, what `describe/2` says as data."
  defdelegate models_json(config, opts \\ []), to: Troupe.Config.Models, as: :json

  @doc """
  `text` as `command` would put it: every quoted `troupe config` command it names is
  `command`'s `config` command instead. What loading warns about is written once, naming
  `troupe`, and `troupe-daemon` has the same `config` subcommands, so a report either
  program prints names the one the person ran.
  """
  @spec as_run_by(String.t(), String.t()) :: String.t()
  def as_run_by(text, "troupe"), do: text
  def as_run_by(text, command), do: String.replace(text, "`troupe config", "`#{command} config")

  @doc "Write a config file the way every writer does: `Troupe.Config.Migrate.write/2`."
  defdelegate write_file(path, map), to: Migrate, as: :write

  @doc "Remove the old spellings of one setting: `Troupe.Config.Migrate.drop_spellings/2`."
  defdelegate drop_spellings(map, path), to: Migrate

  @doc """
  Set one top-level key in a config file and answer the path written: the key's old
  spellings dropped, and the file as it was kept beside it as `.previous`, all through
  `Troupe.Config.Migrate.write/2`, the writer every settings screen uses. A file that is
  not YAML is left alone and the reason answered; a missing one is made.

  The file is edited, not rewritten: the key's own line changes, or is added after the
  last key, and every other line, comments included, stays as it was.
  """
  @spec write_key(Path.t(), [String.t()], term()) :: {:ok, Path.t()} | {:error, String.t()}
  def write_key(path, [key] = key_path, value) do
    with {:ok, map} <- existing(path),
         map = map |> Migrate.drop_spellings(key_path) |> Map.put(key, value),
         :ok <- Migrate.write(path, map) do
      {:ok, path}
    end
  end

  defp existing(path) do
    case Layers.parse(path) do
      :absent -> {:ok, %{}}
      {:ok, map, _text} -> {:ok, map}
      {:error, issue} -> {:error, Issue.format(issue)}
    end
  end

  @doc """
  Whether a workspace is on the user file's `trusted_workspaces`, so its own files may
  set the keys the schema marks trusted.
  """
  @spec trusted?(Path.t()) :: boolean()
  def trusted?(workspace) do
    case Layers.parse(user_path()) do
      {:ok, map, _text} -> Trust.trusted?(workspace, Layers.trust_list(map))
      _ -> false
    end
  end

  # -- building -------------------------------------------------------------------

  defp build(%Layers.Result{values: values} = layers) do
    config =
      Enum.reduce(Schema.keys(), %__MODULE__{}, fn spec, acc ->
        case Map.fetch(values, spec.key) do
          {:ok, value} -> put_key(acc, spec, value, layers)
          :error -> acc
        end
      end)

    %{config | extra: layers.extra, refused: layers.refused.session}
  end

  defp put_key(config, %{key: "models"}, models, _layers) do
    config
    |> put_model(:model, models["default"])
    |> put_model(:small_model, models["cheap"])
    |> put_model(:expensive_model, models["expensive"])
    |> then(&%{&1 | windows: Map.get(models, "windows", %{})})
    |> Map.put(:prices, Map.get(models, "prices", %{}))
  end

  defp put_key(config, %{key: "providers"}, providers, layers),
    do: %{config | providers: parse_providers(providers, layers.refused.providers)}

  defp put_key(config, %{key: "mcp"}, servers, layers),
    do: %{config | mcp: parse_mcp(servers, layers.refused.mcp)}

  defp put_key(config, %{key: "delegation"}, delegation, _layers),
    do: %{config | delegation_ask: Enum.filter(delegation["ask"] || [], &is_binary/1)}

  # A `{env:}` value whose variable is unset is no setting at all, as `field_value/2` says.
  defp put_key(config, %{key: "instructions"}, instructions, _layers),
    do: %{config | instructions_base: field_value(:instructions_base, instructions["base"])}

  defp put_key(config, %{field: nil}, _value, _layers), do: config
  defp put_key(config, %{field: field}, value, _layers), do: Map.put(config, field, field_value(field, value))

  defp put_model(config, _field, nil), do: config
  defp put_model(config, field, model), do: Map.put(config, field, model)

  defp field_value(field, value) when field in [:auth, :approvals], do: enum_atom(value)
  defp field_value(field, value) when field in [:compact_at, :budget_warn_at], do: value / 1
  defp field_value(:read_roots, roots), do: roots |> Enum.filter(&is_binary/1) |> Enum.map(&Path.expand/1)
  defp field_value(_field, {:unset_env, _var, _raw}), do: nil
  defp field_value(_field, value), do: value

  # A `type` that is not written is `openai`, the schema's default. One that is written
  # and names no type never gets here: the loader refuses the file, naming the types.
  defp parse_providers(map, refused) do
    Map.new(map, fn {name, p} ->
      provider = %{
        type: enum_atom(string(p["type"]) || "openai"),
        base_url: string(p["base_url"]),
        api_key: string(p["api_key"]),
        auth: enum_atom(string(p["auth"]) || "api_key"),
        models: parse_models(p["models"]),
        source: :yaml
      }

      {name,
       provider
       |> put_flag(:binds_thinking, p["binds_thinking"])
       |> put_present(:api_version, string(p["api_version"]))
       |> with_refusal(refused[name])}
    end)
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # A server is started from exactly one of `command` and `url`; one with neither or
  # both is refused by the loader, and never started.
  defp parse_mcp(map, refused) do
    Map.new(map, fn {name, entry} ->
      server = %{
        command: string(entry["command"]),
        args: entry |> Map.get("args", []) |> Enum.map(&string/1) |> Enum.reject(&is_nil/1),
        env: entry |> Map.get("env", %{}) |> Map.new(fn {k, v} -> {k, string(v) || ""} end),
        cd: string(entry["cd"]),
        url: string(entry["url"]),
        permission: if(entry["permission"] == "auto", do: :auto, else: :ask),
        timeout_ms: entry["timeout_ms"] || 30_000
      }

      {name,
       server
       |> with_stores(entry)
       |> with_returns(entry)
       |> with_headers(name, entry["headers"])
       |> with_oauth(name, entry["oauth"])
       |> with_refusal(refused[name])}
    end)
  end

  # Where the organisation keeps files, read as `mcp.json`'s `stores` and `files` are: only
  # where the entry says so, so every other server is what it always was.
  defp with_stores(server, %{"stores" => "files", "files" => [_ | _] = names}),
    do: Map.merge(server, %{stores: :files, files: names})

  defp with_stores(server, %{"stores" => "files"}), do: Map.put(server, :stores, :files)
  defp with_stores(server, _entry), do: server

  # A server whose tools return outside text, read as `mcp.json`'s `returns` and
  # `outside_text` are: only where the entry says so.
  defp with_returns(server, %{"returns" => "outside_text", "outside_text" => [_ | _] = names}),
    do: Map.merge(server, %{returns: :outside_text, outside_text: names})

  defp with_returns(server, %{"returns" => "outside_text"}), do: Map.put(server, :returns, :outside_text)
  defp with_returns(server, _entry), do: server

  # Headers for a server over HTTP (Decision 820), read as `mcp.json`'s are: only where
  # there are some, so every other server is what it always was.
  defp with_headers(server, _name, headers) when headers in [nil, %{}], do: server

  defp with_headers(server, name, headers) do
    read = Map.new(headers, fn {k, v} -> {k, string(v) || ""} end)

    case Server.header_problem(read) do
      nil -> Map.put(server, :headers, read)
      why -> Map.put(server, :refused, "#{name}: #{why}")
    end
  end

  # A server that wants the person signed in (Decision 741), read as `mcp.json`'s is.
  defp with_oauth(server, name, oauth) do
    case OAuth.config(oauth) do
      nil -> server
      {:ok, read} -> Map.put(server, :oauth, read)
      {:error, why} -> Map.put(server, :refused, "#{name}: #{why}")
    end
  end

  defp with_refusal(entry, nil), do: entry
  defp with_refusal(entry, why), do: Map.put(entry, :refused, why)

  defp string(value) when is_binary(value) and value != "", do: value
  defp string(_value), do: nil

  # The schema has already said the value is one of these.
  defp enum_atom(value) when is_atom(value), do: value
  defp enum_atom(value), do: Enum.find(enum_atoms(), &(Atom.to_string(&1) == value))

  # Read when a value is, not while this module compiles, so that the config does not
  # recompile with the provider types and everything they reach.
  defp enum_atoms, do: Enum.map(ProviderType.all(), & &1.name) ++ [:api_key, :bearer, :wait, :deny]

  # -- the command line -----------------------------------------------------------

  # Struct fields, as a caller names them. A setting the schema knows is checked the way
  # a file's is — a client that sends `auto_approve: "no"` is refused, not taken at its
  # truthiness — and recorded in the ladder; the rest (the catalog, the attribution a
  # worker sets) is the caller's own and is put as it is.
  defp apply_overrides(config, overrides, layers, sources) do
    Enum.reduce_while(overrides, {:ok, config, layers}, fn
      {_key, nil}, acc ->
        {:cont, acc}

      {key, value}, {:ok, config, layers} ->
        case override(config, key, value) do
          {:ok, config} -> {:cont, {:ok, config, record_override(layers, key, value, sources)}}
          :ignore -> {:cont, {:ok, config, layers}}
          {:error, message} -> {:halt, {:error, override_error(key, message)}}
        end
    end)
  end

  defp override_error(key, message),
    do: %Error{issues: [%Issue{level: :error, source: "command line", key: to_string(key), message: message}]}

  defp override(config, key, value) when is_atom(key) do
    cond do
      key in [:__struct__, :warnings, :refused, :ceilings] or not Map.has_key?(config, key) ->
        :ignore

      spec = field_spec(key) ->
        case override_value(spec.type, value) do
          {:ok, value} when key in [:auth, :approvals] ->
            {:ok, Map.put(config, key, enum_atom(value))}

          {:ok, value} ->
            {:ok, Map.put(config, key, value)}

          :error ->
            {path, _spec} = Schema.by_field(key)

            {:error,
             "#{Enum.join(path, ".")} is set to #{Layers.show(value)}; it must be " <>
               Schema.describe_type(spec.type) <> Schema.hint(path)}
        end

      true ->
        {:ok, Map.put(config, key, value)}
    end
  end

  defp override(_config, _key, _value), do: :ignore

  defp field_spec(field) do
    case Schema.by_field(field) do
      {_path, spec} -> spec
      nil -> nil
    end
  end

  defp override_value(:boolean, value) when is_boolean(value), do: {:ok, value}
  defp override_value({:integer, min}, value) when is_integer(value) and value >= min, do: {:ok, value}
  defp override_value(:fraction, value) when is_number(value) and value > 0 and value <= 1, do: {:ok, value / 1}
  defp override_value(:string, value) when is_binary(value), do: {:ok, value}

  defp override_value({:enum, values}, value) when is_atom(value) or is_binary(value) do
    if to_string(value) in values, do: {:ok, value}, else: :error
  end

  defp override_value(type, _value) when type in [:boolean, :fraction, :string], do: :error
  defp override_value({kind, _}, _value) when kind in [:integer, :enum], do: :error
  # Lists and maps arrive in the struct's own shape from a caller that built them.
  defp override_value(_type, value), do: {:ok, value}

  defp record_override(layers, key, value, sources) do
    case Schema.by_field(key) do
      {path, _spec} ->
        {layer, source} = Map.get(sources, key, {:cli, "command line"})
        record(layers, path, layer, source, value)

      nil ->
        layers
    end
  end

  # The environment's values said to be someone's: a pod's are its worker profile's, which
  # is what set them, and `env` would say only that a variable did.
  defp env_from(layers, nil), do: layers

  defp env_from(layers, {layer, owner}) do
    ladder =
      Map.new(layers.ladder, fn {path, entries} ->
        {path,
         Enum.map(entries, fn
           %{layer: :env, source: var} = entry -> %{entry | layer: layer, source: "#{owner} (#{var})"}
           entry -> entry
         end)}
      end)

    %{layers | ladder: ladder}
  end

  # One more value on a key's ladder, from a layer that is not a file's.
  defp record(layers, path, layer, source, value) do
    entry = %{path: path, layer: layer, source: source, value: value, raw: nil, ignored: nil}
    %{layers | ladder: Map.update(layers.ladder, path, [entry], &(&1 ++ [entry]))}
  end

  # The cached catalog, unless the caller passed one: an explicit option wins over every
  # file, here as everywhere else.
  defp apply_catalog(%__MODULE__{catalog: catalog} = config) when map_size(catalog) > 0, do: config
  defp apply_catalog(%__MODULE__{} = config), do: %{config | catalog: Store.load()}

  @doc "The budget an agent starts with under this config."
  @spec budget(t()) :: Troupe.Budget.t()
  def budget(%__MODULE__{} = config) do
    %Troupe.Budget{
      max_turns: config.max_turns,
      max_input_tokens: config.max_input_tokens,
      max_output_tokens: config.max_output_tokens,
      wall_clock_ms: config.wall_clock_ms
    }
  end

  @doc """
  The token count at which an agent on `model` should compact.

  The window is the model's — declared for it, or reported by its provider — and
  `context_window` only when nothing says otherwise.
  """
  @spec compact_threshold(t(), String.t() | nil) :: pos_integer()
  def compact_threshold(%__MODULE__{} = config, model \\ nil) do
    max(trunc(context_window(config, model || config.model) * config.compact_at), 1)
  end

  @doc """
  The window to plan compaction against for one model: what a provider's `models:`
  entry or `models.windows` declares, else what the catalog last reported, else
  `context_window`.
  """
  @spec context_window(t(), String.t()) :: pos_integer()
  def context_window(%__MODULE__{} = config, model) when is_binary(model) do
    known_window(config, model) || config.context_window
  end

  @doc """
  The window `model` is known to have: what a provider's `models:` entry or
  `models.windows` declares, else what the catalog last reported, else `nil`. Unlike
  `context_window/2` it has no fallback, since `context_window`'s default is a number
  nobody said about this model; a client drawing how full the window is draws it unknown.
  """
  @spec known_window(t(), String.t() | nil) :: pos_integer() | nil
  def known_window(_config, nil), do: nil

  def known_window(%__MODULE__{} = config, model) when is_binary(model) do
    model = resolve_model(config, model)

    declared =
      case model_spec(config, model) do
        %{context: context} when is_integer(context) -> context
        _ -> Map.get(config.windows, model)
      end

    declared || catalog_window(config, model)
  end

  defp catalog_window(config, model) do
    case Map.fetch(config.catalog, model) do
      {:ok, %Catalog{context: context}} -> context
      :error -> nil
    end
  end

  @doc """
  The thinking form the provider's own model list says `model` takes, `:adaptive` or
  `:budget`, else `nil` (Decision 780). Looked for under the id `model` is addressed by,
  then under the id its provider lists it by when a `models:` entry renamed it.
  """
  @spec thinking(t(), String.t() | nil) :: Catalog.thinking() | nil
  def thinking(%__MODULE__{} = config, model) do
    Enum.find_value(listed_names(config, model), fn name ->
      case Map.get(config.catalog, name) do
        %Catalog{thinking: form} -> form
        _ -> nil
      end
    end)
  end

  # The names a listing may know `model` by: the id it is addressed by, then the one its
  # provider lists it by when a `models:` entry renamed it.
  defp listed_names(config, model) do
    model = resolve_model(config, model || config.model)
    wire = target(config, model).model

    listed =
      case split_model(config, model) do
        {nil, _bare} -> wire
        {_provider, _bare} -> hd(String.split(model, "/", parts: 2)) <> "/" <> wire
      end

    Enum.uniq([model, listed])
  end

  @doc """
  Whether `model` reasons: what the provider's own list says where it says so at all, else
  `true` when the model's name is one of Anthropic's, else `nil` for unknown. A pod has no
  listing, so only the name speaks there.
  """
  @spec reasons?(t(), String.t() | nil) :: boolean() | nil
  def reasons?(%__MODULE__{} = config, model) do
    listed =
      Enum.find_value(listed_names(config, model), fn name ->
        case Map.get(config.catalog, name) do
          %Catalog{reasoning: flag} when is_boolean(flag) -> {:said, flag}
          _ -> nil
        end
      end)

    case listed do
      {:said, flag} -> flag
      nil -> if Catalog.thinking(target(config, model).model), do: true
    end
  end

  @doc """
  The effort a call to `model` asks for, with the session's own choice `chosen` (or `nil`):
  `asked`, the choice or else the model entry's; `value`, what is sent, `nil` for none;
  `source`, `:session`, `:model` or `nil`; and `limit`, the ceiling in force, `nil` where
  nothing holds. Every rule about a call's effort lives here, so the request and what a
  client is told agree.

  A choice is not sent to a model known not to reason. A model that thinks when asked for
  nothing is sent a ceiling of `medium` or lower even with no effort set, since its own
  default is `medium` or `high`, and `none` and `minimal` go to it as `low`, the least it
  takes, where a choice or a ceiling made them. Any other model with no effort set is sent
  none: a word could switch its reasoning on.
  """
  @spec effort_in_force(t(), String.t() | nil, String.t() | nil) :: %{
          asked: String.t() | nil,
          value: String.t() | nil,
          source: :session | :model | nil,
          limit: String.t() | nil
        }
  def effort_in_force(%__MODULE__{} = config, model, chosen) do
    entry = target(config, model).reasoning_effort
    chosen = if reasons?(config, model) == false, do: nil, else: chosen
    asked = chosen || entry
    source = effort_source(chosen, entry)
    limit = if config.max_effort != "max", do: config.max_effort

    value = held_effort(asked, limit, source, Catalog.thinks_unasked?(target(config, model).model))
    %{asked: asked, value: value, source: source, limit: limit}
  end

  defp effort_source(chosen, _entry) when is_binary(chosen), do: :session
  defp effort_source(_chosen, entry) when is_binary(entry), do: :model
  defp effort_source(_chosen, _entry), do: nil

  # A model that thinks unasked, with nothing asked of it, is sent a ceiling its default
  # would go past.
  defp held_effort(nil, limit, _source, true) when is_binary(limit) do
    if Effort.higher?(limit, "medium"), do: nil, else: least(limit)
  end

  defp held_effort(nil, _limit, _source, _unasked?), do: nil

  defp held_effort(asked, limit, source, true) when source == :session or is_binary(limit),
    do: asked |> Effort.hold(limit) |> least()

  defp held_effort(asked, limit, _source, _unasked?), do: Effort.hold(asked, limit)

  defp least(value) when value in ["none", "off", "minimal"], do: "low"
  defp least(value), do: value

  @doc """
  Whether a call to `model` may carry a temperature beside the effort `effort`: `false`
  for a model that takes adaptive thinking, which refuses any but the default, or beside an
  effort; `true` for one that takes a budget or does not reason; else `nil` for unknown.
  """
  @spec takes_temperature?(t(), String.t() | nil, String.t() | nil) :: boolean() | nil
  def takes_temperature?(%__MODULE__{} = config, model, effort) do
    named = Catalog.thinking(target(config, model).model)

    cond do
      thinking(config, model) == :adaptive or named == :adaptive -> false
      effort not in [nil, "none", "off"] -> false
      named == :budget or reasons?(config, model) == false -> true
      true -> nil
    end
  end

  @doc """
  Whether `model` binds each thinking block to the conversation it was made in, so that
  its tools must not change during a session (Decisions 867 and 871). Its `models:` entry's
  `binds_thinking` first, then its provider's, then what the provider's own list says of
  it, and last its name (`Catalog.binds_thinking?/1`): a gateway's alias that hides the
  name is said to bind with `binds_thinking: true`, and `false` says one that looks as if
  it does, does not.
  """
  @spec binds_thinking?(t(), String.t() | nil) :: boolean()
  def binds_thinking?(%__MODULE__{} = config, model) do
    model = resolve_model(config, model || config.model)
    wire = target(config, model).model

    {said, listed} =
      case split_model(config, model) do
        {nil, _bare} ->
          {[], wire}

        {provider, bare} ->
          entry = Map.get(provider.models, bare, %{})
          name = hd(String.split(model, "/", parts: 2))
          {[entry[:binds_thinking], provider[:binds_thinking]], name <> "/" <> wire}
      end

    listing =
      Enum.map(Enum.uniq([model, listed]), fn name ->
        case Map.get(config.catalog, name) do
          %Catalog{binds_thinking: flag} -> flag
          _ -> nil
        end
      end)

    case Enum.find(said ++ listing, &is_boolean/1) do
      nil -> Catalog.binds_thinking?(wire)
      flag -> flag
    end
  end

  @doc """
  What a model costs, and who said so: `{entry, :catalog}` when the provider's own
  catalog prices it, else `{entry, :config}` when `models.prices` does, else `nil`
  (Decision 689). The entry is priced per token, as the catalog's are.

  `names` is every name one model goes by, most particular first: the id an agent
  addressed it with, the id that went on the wire, the one the provider answered as.
  Unlike a window, a configured price does not overrule the catalog's: a window is a
  choice a person may make, and a price is a fact about the bill, which the provider's
  own list is nearer to than a copy of it in a file.
  """
  @spec price(t(), String.t() | [String.t()]) :: {Catalog.t(), :catalog | :config} | nil
  def price(%__MODULE__{} = config, names) do
    names = names |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.uniq()
    Enum.find_value(names, &catalog_price(config, &1)) || Enum.find_value(names, &configured_price(config, &1))
  end

  defp catalog_price(config, name) do
    case Map.get(config.catalog, name) do
      %Catalog{} = entry -> if Catalog.priced?(entry), do: {entry, :catalog}
      _ -> nil
    end
  end

  defp configured_price(config, name) do
    case Map.get(config.prices, name) do
      %{"input" => input, "output" => output} = price when is_number(input) and is_number(output) ->
        entry = %Catalog{
          id: name,
          input: per_token(input),
          output: per_token(output),
          cache_read: per_token(price["cache_read"]),
          cache_write: per_token(price["cache_write"])
        }

        {entry, :config}

      _ ->
        nil
    end
  end

  defp per_token(per_mtok) when is_number(per_mtok), do: per_mtok / 1_000_000
  defp per_token(_absent), do: nil

  @doc """
  Split `provider/model` into the named provider and the bare model, or `{nil, model}`
  when the prefix names no configured provider — the session-wide one applies then.
  """
  @spec split_model(t(), String.t()) :: {provider() | nil, String.t()}
  def split_model(%__MODULE__{} = config, model) when is_binary(model) do
    case String.split(model, "/", parts: 2) do
      [name, bare] when is_map_key(config.providers, name) -> {Map.fetch!(config.providers, name), bare}
      _ -> {nil, model}
    end
  end

  # What a named provider declares about one addressable model, or `nil`.
  @spec model_spec(t(), String.t()) :: model() | nil
  defp model_spec(%__MODULE__{} = config, id) when is_binary(id) do
    case split_model(config, id) do
      {%{models: models}, bare} -> Map.get(models, bare)
      {nil, _bare} -> nil
    end
  end

  @doc """
  Where a request for `model` goes, and as what.

  A bare model id goes to the session-wide provider with the session-wide key. A
  `<name>/<model>` id goes to that provider, under its own key and auth scheme, as the
  wire id its `models:` entry declares — which is how `gateway/claude-opus-5` sends
  `eu.anthropic.claude-opus-5` to a gateway that renamed it. `nil` means the default.

  A provider refused for an unset `{env:VAR}` gets `api_key: {:refused, why}`, which
  the adapter answers with that error and no request.
  """
  @spec target(t(), String.t() | nil) :: target()
  def target(%__MODULE__{} = config, model) do
    model = resolve_model(config, model || config.model)

    case split_model(config, model) do
      {nil, bare} ->
        %{
          provider: to_string(config.provider),
          model: bare,
          base_url: config.base_url,
          api_key: key_or_refusal(config.api_key, config.refused),
          auth: config.auth,
          api_version: nil,
          max_output: nil,
          reasoning_effort: nil
        }

      {provider, bare} ->
        spec = Map.get(provider.models, bare)

        %{
          provider: Atom.to_string(provider.type),
          model: (spec && spec.id) || bare,
          base_url: provider.base_url,
          api_key: key_or_refusal(provider.api_key, Map.get(provider, :refused)),
          auth: provider.auth,
          api_version: Map.get(provider, :api_version),
          max_output: spec && spec.max_output,
          reasoning_effort: spec && spec.reasoning_effort
        }
    end
  end

  defp key_or_refusal(key, nil), do: key
  defp key_or_refusal(_key, why), do: {:refused, why}

  @doc """
  Why the default model cannot be asked, or `nil` when it can.

  `{:no_key, provider}` when its provider has no key of its own and no vendor variable
  stands in for one — `ANTHROPIC_API_KEY` or `OPENAI_API_KEY`, which only ever go to the
  vendor's own endpoint — and `{:refused, why}` when a `{env:VAR}` its key or URL reads
  is not set. An OpenAI-compatible gateway configured without a key is not a problem, as
  a local vLLM needs none; nor is the `fake` provider, which asks nobody.

  What a first run is told before anything else: `troupe config` ends its report with the
  next step when this is not `nil`, and plain `troupe` offers the setup.
  """
  @spec key_problem(t()) :: nil | {:no_key, String.t()} | {:refused, String.t()}
  def key_problem(%__MODULE__{} = config) do
    model = resolve_model(config, config.model)
    target = target(config, model)

    name =
      case split_model(config, model) do
        {nil, _bare} -> to_string(config.provider)
        {_provider, _bare} -> model |> String.split("/", parts: 2) |> hd()
      end

    case target.api_key do
      {:refused, why} ->
        {:refused, why}

      key ->
        if keyed?(target.provider, target.base_url, key) or keyless?(target),
          do: nil,
          else: {:no_key, name}
    end
  end

  @doc """
  The variable holding a vendor's own key — `ANTHROPIC_API_KEY`, `OPENAI_API_KEY` — when
  a provider of that type at `base_url` may be sent it, and `nil` for a gateway. What a
  setup offers to reference when a person gives no key of their own.
  """
  @spec vendor_key_var(atom() | String.t(), String.t() | nil) :: String.t() | nil
  defdelegate vendor_key_var(type, base_url), to: Endpoint

  # Whether a request to a provider carries a key, or needs none: its own, the vendor's
  # variable at the vendor's own endpoint, or the nothing at all a local server and the
  # fake take.
  defp keyed?(type, base_url, key) do
    type = to_string(type)

    cond do
      present?(key) -> true
      ProviderType.keyless?(type) -> true
      var = Endpoint.vendor_key_var(type, base_url) -> present?(System.get_env(var))
      true -> false
    end
  end

  # An OpenAI-compatible server that is not OpenAI's is sent no key it was not given,
  # and may well want none; a local server of a type that takes none (`ollama`) wants none.
  defp keyless?(%{provider: "openai", base_url: base_url}),
    do: Endpoint.vendor_key_var("openai", base_url) == nil

  defp keyless?(%{provider: type}), do: ProviderType.keyless?(type)

  defp session_keyed?(%__MODULE__{refused: nil} = config),
    do: keyed?(config.provider, config.base_url, config.api_key)

  defp session_keyed?(%__MODULE__{}), do: false

  defp provider_keyed?(%{refused: why}) when is_binary(why), do: false
  defp provider_keyed?(provider), do: keyed?(provider.type, provider.base_url, provider.api_key)

  @doc "The model an alias names: `default`, `cheap`/`small`, `expensive`; anything else is itself."
  @spec resolve_model(t(), String.t() | atom()) :: String.t()
  def resolve_model(%__MODULE__{} = config, alias) when alias in ["default", :default], do: config.model

  def resolve_model(%__MODULE__{} = config, alias) when alias in ["cheap", :cheap, "small", :small],
    do: config.small_model || config.model

  def resolve_model(%__MODULE__{} = config, alias) when alias in ["expensive", :expensive],
    do: config.expensive_model || config.model

  def resolve_model(%__MODULE__{}, model) when is_binary(model), do: model

  @typedoc "One model this configuration can address, for a picker or a report."
  @type model_choice :: %{
          id: String.t(),
          provider: String.t() | nil,
          model: String.t() | nil,
          context: pos_integer() | nil,
          price: String.t() | nil,
          price_source: :catalog | :config | nil,
          source: atom(),
          key?: boolean()
        }

  @doc """
  Every model this configuration can address: what each named provider declares,
  every bare id with a declared window, whatever the aliases currently name, every id
  `models.prices` prices, and what only the catalog knows — so the value in use is
  always in the list. Each says what it costs and who said so (`price/2`), and where its
  facts came from: `:catalog` when the provider's own list has it, else the files that
  named it (`:config`, or a named provider's `:yaml`).
  """
  @spec models(t()) :: [model_choice()]
  def models(%__MODULE__{} = config) do
    session_key? = session_keyed?(config)

    from_providers = Enum.flat_map(config.providers, &provider_choices/1)
    bare = Enum.map(Enum.sort(config.windows), fn {id, ctx} -> choice(id, nil, id, ctx, :config, session_key?) end)

    current =
      [config.model, config.small_model, config.expensive_model]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&current_choice(config, &1))

    priced = config.prices |> Map.keys() |> Enum.sort() |> Enum.map(&current_choice(config, &1))

    (from_providers ++ bare ++ current ++ priced)
    |> Enum.map(&enrich(&1, config))
    |> Kernel.++(catalog_only(config))
    |> Enum.sort_by(&{&1.provider || "", &1.model || ""})
    |> Enum.uniq_by(& &1.id)
  end

  defp provider_choices({name, provider}) do
    key? = provider_keyed?(provider)

    case Enum.sort(provider.models) do
      [] -> [choice(name <> "/", name, nil, nil, provider.source, key?)]
      models -> Enum.map(models, fn {id, m} -> choice(name <> "/" <> id, name, id, m.context, provider.source, key?) end)
    end
  end

  defp current_choice(config, id) do
    {provider, model} = split_model(config, id)
    name = provider && id |> String.split("/", parts: 2) |> hd()
    key? = if provider, do: provider_keyed?(provider), else: session_keyed?(config)
    choice(id, name, model, context_window(config, id), (provider && provider.source) || :config, key?)
  end

  # A model the provider's own list has is the provider's, whoever else names it: its
  # source says where the facts came from, not which file mentioned it (Decision 778).
  defp enrich(choice, config) do
    case Map.fetch(config.catalog, choice.id) do
      {:ok, entry} ->
        priced(%{choice | context: choice.context || entry.context, source: :catalog}, config)

      :error ->
        priced(choice, config)
    end
  end

  defp priced(choice, config) do
    case price(config, choice.id) do
      {entry, source} -> %{choice | price: Catalog.describe_price(entry), price_source: source}
      nil -> choice
    end
  end

  defp catalog_only(%__MODULE__{} = config) do
    known = Enum.flat_map(config.providers, fn {n, p} -> Enum.map(p.models, &(n <> "/" <> elem(&1, 0))) end)
    session_key? = session_keyed?(config)

    config.catalog
    |> Map.keys()
    |> Kernel.--(known ++ Map.keys(config.windows))
    |> Enum.map(fn id ->
      entry = Map.fetch!(config.catalog, id)
      {provider, model} = split_model(config, id)
      name = provider && id |> String.split("/", parts: 2) |> hd()
      key? = if(provider, do: provider_keyed?(provider), else: session_key?)

      priced(choice(id, name, model, entry.context, :catalog, key?), config)
    end)
  end

  defp choice(id, provider, model, context, source, key?) do
    %{
      id: id,
      provider: provider,
      model: model,
      context: context,
      price: nil,
      price_source: nil,
      source: source,
      key?: key?
    }
  end

  @doc """
  Resolved providers and models with keys masked, for a person to read, what loading
  warned about, and — when no model can be asked (`key_problem/1`) — the next step.

  `command` is the program the person ran, `"troupe-daemon"` unless it says `"troupe"`,
  and the report names that program's subcommands. Only `troupe` sets a provider up by
  asking, and an install may have the daemon without it, so through `troupe-daemon` the
  next step is the file, which any install can write.

  Each provider a refresh would ask has a `catalog:` line saying what the model list came
  from: how many models, from which URL and when, fetched by this run or from the cache,
  or why the provider did not answer (Decision 778). `asked` names the providers this run
  refreshed (`Troupe.LLM.Catalog.Store.ensure/2`), `nil` being the session-wide one, whose
  models' facts are then "from the provider" rather than "from the cache". A model its
  provider does not list says so in place of a window, and one a role names says it loudly,
  with what the provider does serve (Decision 799).
  """
  @spec describe(t(), command: String.t(), asked: [String.t() | nil]) :: String.t()
  def describe(%__MODULE__{} = config, opts \\ []) do
    command = Keyword.get(opts, :command, "troupe-daemon")
    asked = Keyword.get(opts, :asked, [])
    sources = Store.sources()

    answered =
      Enum.filter(asked, fn name ->
        match?(%{error: nil}, Enum.find(sources, &(&1.provider == name)))
      end)

    """
    provider: #{config.provider} base_url=#{config.base_url || "(default)"} key=#{session_key(config)} auth=#{config.auth}
    models: default=#{config.model} cheap=#{config.small_model || "(default)"} expensive=#{config.expensive_model || "(default)"}
    """ <>
      describe_providers(config) <>
      describe_catalog(config, sources, asked, command) <>
      """
      models Troupe can address (use one as models.default; prices are $ per million tokens in/out):
      #{describe_choices(config, sources, answered)}
      config dir: #{Troupe.Paths.display(Troupe.Paths.config_dir())}
      catalog cache: #{Troupe.Paths.display(Store.path())}
      """ <> describe_warnings(config.warnings, command) <> describe_next_step(config, command)
  end

  defp session_key(%__MODULE__{refused: nil} = config),
    do: key_label(config.provider, config.base_url, config.api_key)

  defp session_key(%__MODULE__{}), do: "(refused)"

  # A key of the provider's own, masked, or the vendor variable that stands in for one.
  defp key_label(type, base_url, key) do
    var = if present?(key), do: nil, else: Endpoint.vendor_key_var(type, base_url)
    if var && present?(System.get_env(var)), do: "(#{var})", else: mask(key)
  end

  # One next step, and the simplest file that would have made it unnecessary: a key in
  # the environment and a reference to it, before the gateways most of the rest of this
  # report is about. Through `troupe` the step is `troupe config`; through the daemon it
  # is the file, and what else writes it comes after.
  defp describe_next_step(config, command) do
    path = Troupe.Paths.display(user_path())

    case {key_problem(config), command} do
      {nil, _command} ->
        ""

      {{:refused, _why}, "troupe"} ->
        "next step: the default model's provider is refused (the warning above says why); " <>
          "set the variable it names, or run `troupe config` to set up a provider\n"

      {{:refused, _why}, _command} ->
        "next step: the default model's provider is refused (the warning above says why); " <>
          "set the variable it names, or write another provider into #{path}\n"

      {{:no_key, name}, "troupe"} ->
        """
        next step: #{name} has no key, so no model can be asked. Run `troupe config` to set up a provider.
          The simplest #{path} is
            provider: anthropic
            api_key: "{env:ANTHROPIC_API_KEY}"
          and a gateway such as LiteLLM is `provider: openai` with its `base_url` and `api_key`.
        """

      {{:no_key, name}, _command} ->
        """
        next step: #{name} has no key, so no model can be asked. Write a provider into #{path}; the simplest is
            provider: anthropic
            api_key: "{env:ANTHROPIC_API_KEY}"
          and a gateway such as LiteLLM is `provider: openai` with its `base_url` and `api_key`.
          `troupe config` and the desktop app (This computer > Models) write the same file.
        """
    end
  end

  defp describe_warnings([], _command), do: ""

  defp describe_warnings(warnings, command) do
    "warnings (`#{command} config validate` lists them; `#{command} config migrate` fixes old spellings):\n" <>
      Enum.map_join(warnings, "", &"  #{as_run_by(&1, command)}\n")
  end

  # The providers beside the session-wide one. None is said only when it matters: when the
  # session-wide provider cannot be asked either. Otherwise "none" two lines under a
  # working provider read as no provider at all (#410).
  defp describe_providers(%__MODULE__{providers: providers} = config)
       when map_size(providers) == 0 do
    if key_problem(config),
      do: "other named providers: none configured (add `providers:` to config.yaml)\n",
      else: ""
  end

  defp describe_providers(%__MODULE__{providers: providers}) do
    "other named providers (use as <name>/<model>):\n" <>
      (providers
       |> Enum.sort()
       |> Enum.map_join("", fn {name, p} ->
         "  #{name}: #{p.type} #{p.base_url || "(default url)"} key=#{provider_key(p)} source=#{p.source}" <>
           if(p.auth == :bearer, do: " auth=bearer", else: "") <>
           if(p.models == %{}, do: "", else: " models=" <> describe_models(p.models)) <> "\n"
       end))
  end

  defp provider_key(%{refused: why}) when is_binary(why), do: "(refused)"
  defp provider_key(provider), do: key_label(provider.type, provider.base_url, provider.api_key)

  # What the list was fetched from and when, one line for each provider a refresh asks.
  defp describe_catalog(config, sources, asked, command) do
    case {Store.providers(config), unlisted(config)} do
      {[], ""} ->
        "catalog: no provider to ask; one is asked what it serves once the config gives it a key\n"

      {providers, unlisted} ->
        Enum.map_join(providers, "", fn provider ->
          "catalog: " <>
            describe_source(provider, Store.source(sources, provider), asked, command) <> "\n"
        end) <> unlisted
    end
  end

  # A provider whose type lists its models to nobody with a key (`azure_openai`) says so,
  # rather than reading as one that was never asked.
  defp unlisted(%__MODULE__{} = config) do
    named =
      for {name, p} <- Enum.sort(config.providers),
          is_nil(Map.get(p, :refused)),
          unlisted?(p.type),
          do: {name, p.type}

    session =
      if is_nil(config.refused) and unlisted?(config.provider),
        do: [{"the session-wide provider", config.provider}],
        else: []

    Enum.map_join(named ++ session, "", fn {label, type} ->
      "catalog: #{label} is #{type}, which lists no models to a key; " <>
        "the models the config names are the ones it serves\n"
    end)
  end

  defp unlisted?(type),
    do: match?(%ProviderType{listing: nil, named: true}, ProviderType.fetch(type))

  defp describe_source(provider, nil, _asked, command),
    do:
      "#{source_label(provider)} at #{source_url(provider)} not asked yet; `#{command} models` asks it"

  defp describe_source(provider, %{error: error} = source, asked, _command)
       when is_binary(error) do
    failed = if provider.provider in asked, do: "", else: " " <> ago(source.failed_at)

    kept =
      case source.ids do
        [] -> "nothing of it is cached"
        ids -> "#{length(ids)} of its models from the cache, fetched #{ago(source.fetched_at)}"
      end

    "#{source_label(provider)} at #{source_url(provider)} did not answer#{failed}: #{error}; #{kept}"
  end

  defp describe_source(provider, source, asked, _command) do
    count = if length(source.ids) == 1, do: "1 model", else: "#{length(source.ids)} models"
    cached = if provider.provider in asked, do: "", else: "from the cache, "

    "#{count} from #{source_label(provider)} at #{source.url}, #{cached}fetched #{ago(source.fetched_at)}"
  end

  defp source_label(%{provider: nil, type: type}), do: type
  defp source_label(%{provider: name}), do: name

  defp source_url(%{base_url: nil}), do: "its default URL"
  defp source_url(%{base_url: url}), do: url

  defp ago(nil), do: "never"

  defp ago(%DateTime{} = at), do: Words.ago(at)

  defp describe_choices(config, sources, answered) do
    case models(config) do
      [] ->
        "  (none detected; set models.default or configure a provider)"

      list ->
        roles = config |> Store.roles() |> Enum.map(&elem(&1, 1))

        Enum.map_join(list, "\n", fn choice ->
          "  " <>
            String.pad_trailing(choice.id, 44) <>
            " " <>
            describe_choice(config, choice, roles, sources, answered) <>
            in_use(config, choice.id)
        end)
    end
  end

  defp describe_choice(config, choice, roles, sources, answered) do
    case served(config, choice, sources) do
      {:not_served, source, nearest} ->
        if choice.id in roles,
          do: not_served(source, nearest),
          else: unserved(choice, source, answered)

      _served_or_unknown ->
        describe_model(choice, answered)
    end
  end

  # A named provider that declares no models is in the list as `name/`, which names no
  # model to look for.
  defp served(_config, %{model: nil}, _sources), do: :unknown
  defp served(config, choice, sources), do: Store.served(config, choice.id, sources)

  # Loud, and with what to use instead: a model the provider does not list cannot run a
  # turn, and its default window and missing price were the only hint there was (#410).
  defp not_served(source, nearest) do
    more = length(source.ids) - length(nearest)

    "NOT SERVED by #{source_label(source)}; it serves #{Enum.join(nearest, ", ")}" <>
      if(more > 0, do: " and #{more} more", else: "")
  end

  # Any other model the provider does not list says so where its window would be: the one
  # it has is `context_window`'s fallback, which nobody said (Decision 799). A price the
  # config gives it is still said: someone wrote it down.
  defp unserved(choice, source, answered) do
    [
      "not served by #{source_label(source)}",
      choice.price && describe_price(choice),
      facts_from(choice, answered),
      if(choice.key?, do: nil, else: "no key")
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(", ")
  end

  # Plain commas, as `mask/1` has plain dots: this is printed to a console.
  defp describe_model(%{context: context, key?: key?} = model, answered) do
    [
      context && "#{div(context, 1000)}k ctx",
      describe_price(model),
      facts_from(model, answered),
      if(key?, do: nil, else: "no key")
    ]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join(", ")
  end

  # Who said what a call costs, and a model nobody priced said out loud: its calls count
  # as free wherever spend is added up, unless the gateway prices them itself. A price from
  # the provider's list is the model's, whose source follows it.
  defp describe_price(%{price: nil}), do: "no price"
  defp describe_price(%{price: price, price_source: :config}), do: price <> " (models.prices)"
  defp describe_price(%{price: price}), do: price

  # Where a model's facts came from: its provider, which answered this run; the cache of
  # what the provider said before; or the files that name it.
  defp facts_from(%{source: :catalog, provider: provider}, answered),
    do: if(provider in answered, do: "from the provider", else: "from the cache")

  defp facts_from(%{source: _config}, _answered), do: "from your config"

  defp in_use(config, id) do
    cond do
      id == config.model -> "  <- default"
      id == config.small_model -> "  <- cheap"
      id == config.expensive_model -> "  <- expensive"
      true -> ""
    end
  end

  defp describe_models(models) do
    Enum.map_join(Enum.sort(models), ",", fn {name, %{id: id}} -> if id == name, do: name, else: "#{name}->#{id}" end)
  end

  @doc """
  A secret as a person may see it: its first four and last two characters at most, with
  `...` between, in ASCII because it is printed to a console, and the Windows one shows
  anything else as a stray character or two.
  """
  @spec mask(term()) :: String.t()
  def mask(nil), do: "(none)"
  def mask(""), do: "(empty)"
  def mask(key) when is_binary(key) and byte_size(key) <= 8, do: "****"
  def mask(key) when is_binary(key), do: binary_part(key, 0, 4) <> "..." <> binary_part(key, byte_size(key) - 2, 2)
  def mask(_other), do: "****"

  @doc """
  The config as a crash report or `inspect` prints it (Decision 857): the session-wide key
  and each named provider's as `:redacted`, and each MCP server's `env` and `headers` as
  their names (`redacted_server/1`). An unset key stays `nil`, so a report still says
  which were set. For printing only; a session goes on with the config it holds.
  """
  @spec redacted(t()) :: t()
  def redacted(%__MODULE__{} = config) do
    %{
      config
      | api_key: redacted_key(config.api_key),
        providers: Map.new(config.providers, fn {name, provider} -> {name, redacted_provider(provider)} end),
        mcp: Map.new(config.mcp, fn {name, server} -> {name, redacted_server(server)} end)
    }
  end

  @doc """
  One MCP server's entry with its `env` and `headers` as their names, sorted: either can
  hold a credential, and the names are what someone reading a report needs. Atom or string
  keys, as a session and `mcp.check` hold one.
  """
  @spec redacted_server(term()) :: term()
  def redacted_server(%{} = server) do
    Enum.reduce([:env, :headers, "env", "headers"], server, fn key, server ->
      case server do
        %{^key => %{} = values} -> Map.put(server, key, values |> Map.keys() |> Enum.sort())
        _other -> server
      end
    end)
  end

  def redacted_server(other), do: other

  defp redacted_provider(%{api_key: key} = provider), do: %{provider | api_key: redacted_key(key)}
  defp redacted_provider(provider), do: provider

  defp redacted_key(nil), do: nil
  defp redacted_key(_key), do: :redacted

  @env_reference ~r/\{env:([A-Za-z_][A-Za-z0-9_]*)\}/

  @doc """
  Replace every `{env:VAR}` reference in a value with its value, an unset one with an
  empty string.

  For showing a person what a file would hold and for trying a key out, never for
  loading: `load/3` refuses what an unset variable feeds instead
  (`Troupe.Config.Layers.interpolate/1`).
  """
  @spec interpolate(term()) :: term()
  def interpolate(value) when is_binary(value) do
    Regex.replace(@env_reference, value, fn _match, name -> System.get_env(name) || "" end)
  end

  def interpolate(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {key, interpolate(value)} end)
  end

  def interpolate(list) when is_list(list), do: Enum.map(list, &interpolate/1)
  def interpolate(other), do: other

  # One provider's `models:` block as model specs. Public because
  # `Troupe.Config.OpenCode` maps opencode's own shape onto the same specs.
  @spec parse_models(term()) :: %{optional(String.t()) => model()}
  defp parse_models(map) when is_map(map) do
    Map.new(map, fn {name, m} ->
      m = if is_map(m), do: m, else: %{}
      name = to_string(name)

      {name,
       %{
         id: to_string(string(Map.get(m, "id")) || name),
         context: positive(Map.get(m, "context")),
         max_output: positive(Map.get(m, "max_output")),
         reasoning_effort: effort(Map.get(m, "reasoning_effort"))
       }
       |> put_flag(:binds_thinking, Map.get(m, "binds_thinking"))}
    end)
  end

  defp parse_models(_other), do: %{}

  # Only where the file says it (Decision 871), so every other entry is what it was.
  defp put_flag(map, key, value) when is_boolean(value), do: Map.put(map, key, value)
  defp put_flag(map, _key, _unset), do: map

  @doc false
  @spec positive(term()) :: pos_integer() | nil
  def positive(n) when is_integer(n) and n > 0, do: n
  def positive(_), do: nil

  @doc false
  @spec effort(term()) :: String.t() | nil
  def effort(e) when is_binary(e) and e != "", do: e
  def effort(e) when is_integer(e) and e > 0, do: Integer.to_string(e)
  def effort(_), do: nil

  defp present?(value), do: is_binary(value) and value != ""
end

# A crash report, `:sys.get_status/1` and a stray `inspect` print a config through this, and
# a supervisor's child specs carry one (Decision 857): the keys and each MCP server's `env`
# and `headers` by name, never their values.
defimpl Inspect, for: Troupe.Config do
  def inspect(config, opts), do: Inspect.Any.inspect(Troupe.Config.redacted(config), opts)
end
