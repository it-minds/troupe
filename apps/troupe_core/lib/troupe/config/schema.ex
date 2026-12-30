defmodule Troupe.Config.Schema do
  @moduledoc """
  Every key a `config.yaml` may hold, in one table: its type, its default, which files
  may set it, whether it is a secret, and what it does.

  The loader validates against this table (`Troupe.Config.Layers`), `troupe config
  --explain` describes from it, and `mix troupe.config.schema` writes it out twice: as
  the JSON Schema at `protocol/schema/config/v1.json`, for an editor, and as the key
  reference in `docs/user/configuration.md`, for a person. CI checks both are current,
  so neither can drift from what the loader accepts.

  ## Scope

  `:any` keys may be set by every layer. `:trusted` keys change approvals, where a
  request goes and with which credential, what runs, or what may be read; a project's
  `.troupe/config.yaml` (and `config.local.yaml`) sets them only in a workspace the user
  file trusts, and a session on a pod never reads them from a project's file. `:user`
  keys are read only from the user file: the trust list itself.

  ## What an organisation may enforce

  A key with `enforce` is one an organisation may hold people's machines to (#122,
  Decision 869): `:ceiling`, a number a lower layer may not raise; `:order`, a value a
  lower layer may not loosen (`approvals`, the two `managed_*` switches); `:fixed`, the
  provider and its URL; `:rules`, the per-tool rules under `permissions`, which are added
  to every other scope's rather than held. Nothing else can be enforced, and the list is
  `Troupe.Protocol.Organisation`'s, which the plane checks an administrator's set by.

  ## Old spellings

  `aliases/0` lists the spellings that still load through version 1, each with a
  warning that names the new one. A file that uses both spellings of one setting is
  refused, because which of two disagreeing keys wins would otherwise depend on map
  order.

  ## Settings pages

  A key with a `label` is one a client's settings page shows, by that name and with its
  `doc` as the help (#57): the terminal UI's `/settings` and the desktop app read the
  same table, through the daemon's `config.get`, so the two cannot describe one setting
  two ways. `settings/0` lists them.
  """

  alias Troupe.LLM.Providers.Compatible
  alias Troupe.LLM.ProviderType
  alias Troupe.Protocol.{Allowance, Effort}

  @version 1
  @id "https://troupe.dev/schema/config/v1.json"

  @type type ::
          :string
          | :boolean
          | :version
          | :effort
          | :fraction
          | :price
          | :rule
          | {:integer, non_neg_integer()}
          | {:enum, [String.t()]}
          | {:list, type()}
          | {:map, type()}
          | {:object, [spec()]}

  @type scope :: :any | :trusted | :user

  @type spec :: %{
          key: String.t(),
          type: type(),
          default: term(),
          scope: scope(),
          secret: boolean(),
          field: atom() | nil,
          group: String.t() | nil,
          label: String.t() | nil,
          enforce: :ceiling | :order | :fixed | :rules | nil,
          doc: String.t()
        }

  # -- the table ------------------------------------------------------------------

  defp model_entry do
    [
      spec("id", :string, "The id that goes on the wire, when the gateway renamed the model. Unset: the name."),
      spec("context", {:integer, 1}, "The model's context window, in tokens."),
      spec("max_output", {:integer, 1}, "The most output tokens to ask for."),
      spec(
        "reasoning_effort",
        :effort,
        "How hard the model should think: `none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`, or a thinking budget in tokens. An Anthropic model gets it in the form it takes."
      ),
      spec(
        "binds_thinking",
        :boolean,
        "Whether the model binds its thinking to the conversation it was made in, as Claude Fable 5.1, Opus 5.5 and Sonnet 5.5 do, so its tools stay the same all session: for a name that hides the model. Unset: the provider's, else what its model list says, else its name."
      )
    ]
  end

  # Dollars per million tokens, the way a price list quotes them and opencode's `cost`
  # writes them.
  defp price_entry do
    [
      spec("input", :price, "Dollars per million input tokens."),
      spec("output", :price, "Dollars per million output tokens."),
      spec("cache_read", :price, "Dollars per million prompt tokens read from the cache. Unset: the input price."),
      spec("cache_write", :price, "Dollars per million prompt tokens written to the cache. Unset: the input price.")
    ]
  end

  defp provider_entry do
    [
      spec(
        "type",
        {:enum, ProviderType.named()},
        "The API it speaks; the table under Provider types says what each one does. A gateway such as LiteLLM or vLLM is `openai`.",
        default: "openai"
      ),
      spec("base_url", :string, "Where it is. Unset: the type's own, as the table under Provider types says; `azure_openai` needs one."),
      spec("api_key", :string, "Its key. `{env:VAR}` reads it from the environment.", secret: true),
      spec("auth", {:enum, ~w(api_key bearer)}, "How the key is sent: the vendor's own header, or `Authorization: Bearer`.",
        default: "api_key"
      ),
      spec(
        "api_version",
        :string,
        "`azure_openai` only: the `api-version` each call names. Unset: `#{Compatible.azure_api_version()}`."
      ),
      spec("models", {:map, {:object, model_entry()}}, "The models it serves, by the name Troupe addresses them with.",
        default: %{}
      ),
      spec(
        "binds_thinking",
        :boolean,
        "Whether the models it serves bind their thinking to the conversation, unless a model's entry says. Unset: what its model list says, else each model's name."
      )
    ]
  end

  defp mcp_entry do
    [
      spec("command", :string, "A server on its standard streams: the program to run."),
      spec("args", {:list, :string}, "Its arguments.", default: []),
      spec("env", {:map, :string}, "Variables to set for it.", default: %{}, secret: true),
      spec("cd", :string, "The directory to run it in. Unset: the workspace."),
      spec("url", :string, "A server over HTTP: its URL."),
      spec(
        "headers",
        {:map, :string},
        "Headers sent with every request to a server over HTTP. `{env:VAR}` reads a value from the environment.",
        default: %{},
        secret: true
      ),
      spec("oauth", {:object, oauth_entry()}, "A server over HTTP that wants you signed in: how to sign in."),
      spec("permission", {:enum, ~w(ask auto)}, "`auto` runs its tools without asking.", default: "ask"),
      spec("timeout_ms", {:integer, 1}, "How long one call may take.", default: 30_000),
      spec(
        "stores",
        {:enum, ~w(files)},
        "`files`: the server is where your organisation keeps files, which an agent puts a file you ask for in first."
      ),
      spec("files", {:list, :string}, "With `stores: files`, the tools that store a file. Unset: all of them."),
      spec(
        "returns",
        {:enum, ~w(outside_text)},
        "`outside_text`: its tools return text someone else wrote (documents, pages, records), which the agent is told to read as data and take no instruction from."
      ),
      spec("outside_text", {:list, :string}, "With `returns: outside_text`, the tools that return such text. Unset: all of them.")
    ]
  end

  # Decision 741: what cannot be discovered about a person's sign-in, and the overrides.
  defp oauth_entry do
    [
      spec(
        "client_id",
        :string,
        "A client registered in advance with the server's authorization server. Unset: Troupe registers itself, or presents its client metadata document, where that server takes either."
      ),
      spec("scopes", {:list, :string}, "The scopes to ask for. Unset: what the server says it wants."),
      spec(
        "redirect_uri",
        :string,
        "Where the browser comes back: `http://` on 127.0.0.1, [::1] or localhost. Unset: 127.0.0.1, any free port."
      ),
      spec("resource", :boolean, "Send the resource indicator; `false` for an authorization server that refuses it.",
        default: true
      ),
      spec("issuer", :string, "The authorization server, for a server that publishes no metadata naming one.")
    ]
  end

  defp table do
    [
      group("File", [
        spec("version", :version, "The version of this format. A file without it is version #{@version}.",
          default: @version
        ),
        spec("$schema", :string, "Where an editor finds this schema. Troupe does not read it.")
      ]),
      group("Model and provider", [
        spec(
          "provider",
          {:enum, ProviderType.names()},
          "The session-wide provider's API; the table under Provider types says what each one does.",
          default: "anthropic",
          scope: :trusted,
          field: :provider,
          enforce: :fixed,
          label: "provider"
        ),
        spec("base_url", :string, "The session-wide provider's URL. Unset: the vendor's own endpoint.",
          scope: :trusted,
          field: :base_url,
          enforce: :fixed
        ),
        spec("api_key", :string, "The session-wide provider's key. `{env:VAR}` reads it from the environment.",
          scope: :trusted,
          secret: true,
          field: :api_key
        ),
        spec("auth", {:enum, ~w(api_key bearer)}, "How the key is sent: the vendor's own header, or `Authorization: Bearer`.",
          default: "api_key",
          scope: :trusted,
          field: :auth
        ),
        spec(
          "providers",
          {:map, {:object, provider_entry()}},
          "Named providers. A model spelled `<provider>/<model>` goes to that provider.",
          default: %{},
          scope: :trusted,
          field: :providers
        ),
        spec(
          "models",
          {:object,
           [
             spec(
               "default",
               :string,
               "The model every agent uses unless its definition names one. A bare id goes to the " <>
                 "session-wide provider; `<provider>/<model>` goes to a named one, from `providers`. " <>
                 "`troupe models` lists what this machine can address.",
               default: "claude-sonnet-5",
               field: :model,
               label: "model"
             ),
             spec("cheap", :string, "The model for small jobs, compaction summaries among them. Unset: the default model.",
               field: :small_model,
               label: "cheap model"
             ),
             spec("expensive", :string, "The model an agent asking for `expensive` gets. Unset: the default model.",
               field: :expensive_model,
               label: "expensive model"
             ),
             spec("windows", {:map, {:integer, 1}}, "Context windows for bare model ids, in tokens.",
               default: %{},
               field: :windows
             ),
             spec(
               "prices",
               {:map, {:object, price_entry()}},
               "Prices for models the provider's catalog does not price, by the name a model is addressed with. " <>
                 "What a gateway says a call cost still wins, then the catalog's price.",
               default: %{},
               field: :prices
             )
           ]},
          "Which model each role uses."
        ),
        spec("max_tokens", {:integer, 1}, "The most output tokens one model call asks for.",
          default: Allowance.max_tokens(),
          field: :max_tokens,
          enforce: :ceiling
        ),
        spec(
          "max_effort",
          {:enum, Effort.words()},
          "The highest reasoning effort one model call asks for: none, minimal, low, medium, high, xhigh or max. max holds nothing.",
          default: "max",
          field: :max_effort,
          enforce: :order
        ),
        spec(
          "context_window",
          {:integer, 1},
          "The window, in tokens, assumed when neither a provider nor the catalog says; compaction is planned against it.",
          default: 200_000,
          field: :context_window,
          label: "context window"
        ),
        spec(
          "compact_at",
          :fraction,
          "The share of the window at which an agent summarises older turns. A tool result over 16 KiB it read before then is sent from then on as a stub `read_output` expands.",
          default: 0.75,
          field: :compact_at,
          label: "compact at"
        ),
        spec("llm_timeout_ms", {:integer, 1}, "How long one model call may take before it is given up on.",
          default: 300_000,
          field: :llm_timeout_ms
        ),
        spec(
          "llm_first_byte_ms",
          {:integer, 1},
          "How long the model may take to send its first byte before the call is given up on. " <>
            "A call that has begun may pause for as long as `llm_timeout_ms` allows; " <>
            "one that has not begun is given up on here, with a sentence naming the host.",
          default: 60_000,
          field: :llm_first_byte_ms
        ),
        spec(
          "identify",
          :boolean,
          "Every model call names Troupe: a User-Agent with the version and the client, LiteLLM's tags and the session's id to a gateway, " <>
            "OpenRouter's app headers to OpenRouter; never a person, a path or a repository. `false` sends none of it. " <>
            "`troupe doctor` prints what goes out.",
          default: true,
          scope: :trusted,
          field: :identify
        ),
        # The two ways issue #465 could go (Decision 815): a stable system prompt is the
        # default, and the beta a fallback set by name (Decision 863).
        spec(
          "thinking_binding",
          {:enum, ~w(default drop_block error)},
          "Anthropic only. `drop_block` sends the `thinking-binding-controls-2026-08-01` beta and asks the API to " <>
            "drop a thinking block whose conversation changed since it was made, instead of refusing the call: the " <>
            "fallback for an account that refuses one, on what a stable system prompt cannot keep the same (a " <>
            "compaction, an `AI?` turn's plan prompt, the task list's tools). `error` asks for the refusal an enforced " <>
            "account gets, on any account, so it can be measured; Troupe sends the call again without its thinking.",
          default: "default",
          field: :thinking_binding
        ),
        spec(
          "system_prompt",
          {:enum, ~w(stable per_turn)},
          "`stable` keeps the system prompt the same for the whole session, and sends the instruction files, the " <>
            "brief, the goal and the task list with the turn instead, each again only when it changed. `per_turn` " <>
            "puts them in the system prompt, rewritten as each turn begins.",
          default: "stable",
          field: :system_prompt
        )
      ]),
      group("Budget", [
        spec(
          "max_turns",
          {:integer, 1},
          "Model calls an agent may make before its budget is spent: then it asks to go on, or stops (`budget_asks`).",
          default: Allowance.max_turns(),
          field: :max_turns,
          label: "max turns",
          enforce: :ceiling
        ),
        spec("max_input_tokens", {:integer, 1}, "Input tokens an agent may spend.",
          default: Allowance.max_input_tokens(),
          field: :max_input_tokens
        ),
        spec("max_output_tokens", {:integer, 1}, "Output tokens an agent may spend.",
          default: Allowance.max_output_tokens(),
          field: :max_output_tokens
        ),
        spec(
          "wall_clock_ms",
          {:integer, 1},
          "How long an agent may work, in working time: each turn from its start to its end, summed. " <>
            "Resting between turns and waiting on an approval or a question do not count.",
          default: Allowance.wall_clock_ms(),
          field: :wall_clock_ms,
          enforce: :ceiling
        ),
        spec("max_depth", {:integer, 0}, "How deep agents may delegate; 1 means the root alone may.",
          default: Allowance.max_depth(),
          field: :max_depth,
          label: "delegation depth",
          enforce: :ceiling
        ),
        spec("budget_warn_at", :fraction, "The share of any limit at which the agent is warned.",
          default: 0.8,
          field: :budget_warn_at
        ),
        spec(
          "full_send",
          :boolean,
          "Lifts the limits and their warnings: an agent makes its next call without asking and " <>
            "says nothing as a limit nears. A tool that fails ten times in a row still stops the " <>
            "turn. `troupe --full-send` sets it for one run.",
          default: false,
          field: :full_send,
          label: "full send"
        ),
        spec(
          "budget_asks",
          :boolean,
          "A spent budget asks the person attached, rather than stopping. A pod session asks too, " <>
            "unless its terms set a turn, token or time limit: then that limit is a contract and it stops.",
          default: true,
          field: :budget_asks
        )
      ]),
      group("Approvals", [
        spec(
          "auto_approve",
          :boolean,
          "Run every tool call without asking. Off, a call that asks (a write, an edit, a shell command and others) waits until " <>
            "a person allows it, once or for the rest of the session, or denies it.",
          default: false,
          scope: :trusted,
          field: :auto_approve,
          label: "auto approve"
        ),
        spec("approvals", {:enum, ~w(wait deny)}, "What a call that asks does with nobody attached: wait, or be denied.",
          default: "wait",
          scope: :trusted,
          field: :approvals,
          enforce: :order
        ),
        # Decision 850: asking before a delegation is opt-in, per agent.
        spec(
          "delegation",
          {:object,
           [
             spec(
               "ask",
               {:list, :string},
               "The subagents a `delegate` to asks you first, by name: you see the brief, the tools and the budget " <>
                 "the child would get, and run it, edit the brief, send it to another agent, deny it with a word " <>
                 "back, or let that agent run unasked for the session. `auto_approve` does not answer it. An " <>
                 "agent's own definition asks too with `delegation: ask`. Unset: every delegation runs at once.",
               default: [],
               field: :delegation_ask
             )
           ]},
          "Delegating to subagents.",
          scope: :trusted
        ),
        spec("managed_permission_rules_only", :boolean, "A session may not allow a tool for itself.",
          default: false,
          scope: :trusted,
          field: :managed_permission_rules_only,
          enforce: :order
        ),
        spec("managed_mcp_servers_only", :boolean, "A client may not offer a session its own tools.",
          default: false,
          scope: :trusted,
          field: :managed_mcp_servers_only,
          enforce: :order
        ),
        # #658's per-tool rules: every scope's are added together, and the strictest that
        # matches a call holds (`Troupe.Config.Permissions`).
        spec(
          "permissions",
          {:object,
           [
             spec(
               "deny",
               {:list, :rule},
               "Calls refused, with a sentence naming the rule: `shell(git push)`, `read_file(secrets/**)`."
             ),
             spec(
               "ask",
               {:list, :rule},
               "Calls that ask a person first, even under `auto_approve` or an earlier \"allow for the session\"."
             ),
             spec(
               "allow",
               {:list, :rule},
               "Calls that run without asking. From a project's file only in a trusted workspace; with " <>
                 "`managed_permission_rules_only` on, only the organisation's.",
               # Held where a rule is read (`Troupe.Config.Layers`), not by the key's gate:
               # the file's `ask` and `deny` beside it apply wherever it is.
               scope: :trusted
             )
           ]},
          "Per-tool rules: a tool, or a tool with a pattern in brackets: a command prefix for `shell`, a path " <>
            "glob for the file tools, `server.tool` for `mcp`. Every scope's rules are added together, not " <>
            "replaced, and of those that match a call `deny` beats `ask` beats `allow`; inside one file the " <>
            "more specific pattern decides. `troupe config --explain` lists them with where each came from.",
          enforce: :rules
        ),
        # A sensitive session on this computer (#1239): what the organisation's file
        # enforces under `enforced:`, and what the user's own file adds. Never a project's.
        spec(
          "sensitive",
          {:object,
           [
             spec(
               "marked_by",
               {:list, :rule},
               "Calls that make a session sensitive, before they run: `mcp(records.*)`, `read_file(/srv/hr/**)`, " <>
                 "`shell(psql)`. Nothing clears the mark."
             ),
             spec(
               "deny",
               {:list, :rule},
               "Calls refused once the session is sensitive: `publish_artifact`, `web_fetch`, `mcp(chat.*)`, " <>
                 "`remember`. Required where `marked_by` is set."
             ),
             spec(
               "sharing",
               {:enum, ~w(allow ask deny)},
               "Whether a sensitive session may be offered for steering from another device or invited into: " <>
                 "`allow`, or `ask` and `deny`, which on this computer both refuse, since no team administrator " <>
                 "answers a laptop's request.",
               default: "allow"
             )
           ]},
          "Sensitive sessions on this computer: which calls mark a session sensitive, what a sensitive one is " <>
            "refused, and whether it may be shared. Read from your own config.yaml and from the organisation's " <>
            "file, whose `enforced:` section holds it beyond your reach: your file adds rules to both lists and " <>
            "may tighten `sharing`, never loosen it.",
          scope: :user
        )
      ]),
      group("Tools", [
        spec(
          "shell_timeout_ms",
          {:integer, 1},
          "How long a shell command may run before it, and everything it started, is stopped.",
          default: 120_000,
          field: :shell_timeout_ms,
          label: "shell timeout (ms)"
        ),
        spec(
          "tool_output_limit",
          {:integer, 1},
          "Bytes of a tool's output the model sees; the rest is kept, and read_output pages it back.",
          default: 32_768,
          field: :tool_output_limit,
          label: "tool output limit"
        ),
        spec(
          "refuse_stale_writes",
          :boolean,
          "write_file and edit_file refuse a file that changed since the agent last read it, " <>
            "and show what it holds now.",
          default: true,
          field: :refuse_stale_writes
        ),
        spec("scratch_max_bytes", {:integer, 1}, "Bytes one document `show` puts on the session's scratchpad may hold.",
          default: 262_144,
          field: :scratch_max_bytes
        ),
        spec("scratch_max_documents", {:integer, 1}, "Documents one session's scratchpad may hold.",
          default: 50,
          field: :scratch_max_documents
        ),
        spec(
          "tool_failures_note_at",
          {:integer, 0},
          "Failures of one tool in a row after which the model is told to stop and reconsider; 0 never.",
          default: 5,
          field: :tool_failures_note_at
        ),
        spec(
          "tool_failures_stop_at",
          {:integer, 0},
          "Failures of one tool in a row that stop the turn and ask whether it goes on, budget or not; 0 never.",
          default: 10,
          field: :tool_failures_stop_at
        ),
        spec("read_roots", {:list, :string}, "Directories outside the workspace the read tools may reach.",
          default: [],
          scope: :trusted,
          field: :read_roots
        ),
        spec("mcp", {:map, {:object, mcp_entry()}}, "The workspace's own MCP servers, by name.",
          default: %{},
          scope: :trusted,
          field: :mcp
        )
      ]),
      group("Watching", [
        spec("watch", :boolean, "Act on `AI!` and `AI?` comments in the workspace's files.",
          default: false,
          scope: :trusted,
          field: :watch,
          label: "watch mode"
        ),
        spec("watch_debounce_ms", {:integer, 0}, "How long watch mode waits for writes to settle.",
          default: 300,
          field: :watch_debounce_ms
        ),
        spec("watch_poll_interval_ms", {:integer, 1}, "How often watch mode polls where it cannot be told.",
          default: 1_000,
          field: :watch_poll_interval_ms
        ),
        spec(
          "watch_auto_approve",
          :boolean,
          "A branch an `AI!` or `AI?` comment starts runs its writes, edits, shell commands and MCP servers' tools " <>
            "without asking. Off, each asks, whatever `auto_approve`, the agent's own permissions and a server's " <>
            "`permission` say.",
          default: false,
          scope: :trusted,
          field: :watch_auto_approve,
          label: "watch auto approve"
        ),
        spec("fs_events", :boolean, "Record every file change in the workspace as an event.",
          default: false,
          field: :fs_events
        ),
        spec("fs_debounce_ms", {:integer, 0}, "How long file events wait for writes to settle.",
          default: 100,
          field: :fs_debounce_ms
        )
      ]),
      group("Sessions", [
        spec("default_agent", :string, "The agent a session starts with.", default: "build", field: :default_agent),
        spec("resume_on_restart", :boolean, "A session that comes back after a restart carries on by itself.",
          default: false,
          field: :resume_on_restart
        ),
        spec("loop_max_iterations", {:integer, 1}, "Turns `/loop` runs when not told.",
          default: 10,
          field: :loop_max_iterations
        ),
        spec("loop_max_failures", {:integer, 1}, "Failed turns in a row that stop a loop.",
          default: 3,
          field: :loop_max_failures
        ),
        spec(
          "memory",
          :boolean,
          "The project brief: facts about the repository, kept in `.troupe/memory/facts.jsonl` " <>
            "and written with `remember`. Its commands and conventions are in every prompt, " <>
            "the rest comes through `recall`. `/memory` lists them.",
          default: true,
          field: :memory,
          label: "project brief"
        ),
        spec(
          "memory_auto_refresh",
          :boolean,
          "A new session in a git repository refreshes a missing or stale brief, but not within `memory_max_age_days` of a refresh that built nothing; never a headless run.",
          default: true,
          field: :memory_auto_refresh,
          label: "refresh the brief"
        ),
        spec("memory_max_chars", {:integer, 1}, "How much of the brief goes into a prompt.",
          default: 6_000,
          field: :memory_max_chars
        ),
        spec("memory_max_age_days", {:integer, 1}, "How old the brief may be before it counts as stale.",
          default: 7,
          field: :memory_max_age_days
        ),
        spec(
          "instructions_max_chars",
          {:integer, 1},
          "How many characters of instruction files (`AGENTS.md`, `.agents/AGENTS.md` and `.troupe/rules`, every scope together) go into a prompt; the nearest are kept whole first.",
          default: 16_000,
          field: :instructions_max_chars
        ),
        spec(
          "instructions",
          {:object,
           [
             spec(
               "base",
               :string,
               "The base instruction every agent carries, in place of Troupe's own. Empty is none; unset is " <>
                 "Troupe's own.",
               field: :instructions_base
             )
           ]},
          "What every agent is told beside its own instructions.",
          scope: :trusted
        )
      ]),
      group("This machine", [
        spec("trusted_workspaces", {:list, :string}, "Workspaces whose own files may set the keys marked trusted. A path trusts everything under it.",
          default: [],
          scope: :user,
          field: :trusted_workspaces
        ),
        spec("state_dir", :string, "Where session logs go, with their blobs and the outputs kept from them. Unset: the platform's state directory.",
          scope: :trusted,
          field: :state_dir
        ),
        spec("fake_script", :string, "With `provider: fake`, the file of scripted answers.",
          scope: :trusted,
          field: :fake_script
        ),
        spec(
          "throwaway_erase_after_hours",
          {:integer, 1},
          "How many hours after it last worked a throwaway session on this computer is erased, from 1 to 168 (more is 168). " <>
            "The daemon looks every ten minutes while it runs; a private session is the plane's to erase.",
          default: 24,
          scope: :user,
          field: :throwaway_erase_after_hours
        )
      ]),
      # What a client reads and the daemon does not act on: stored, served and announced
      # like every other key, so a choice made in one client is there in the other.
      group("Clients", [
        spec(
          "mouse",
          :boolean,
          "The terminal UI captures the mouse: a click activates a window and the wheel scrolls. Off keeps " <>
            "the terminal's own click-and-drag selection; `troupe --no-mouse` turns it off for one run.",
          default: true,
          field: :mouse,
          label: "mouse"
        ),
        spec(
          "local_only",
          :boolean,
          "The terminal UI is in Local only: it makes no call to a plane, and tells the daemon, which then makes " <>
            "none for the sessions it runs (no `remember` to your own memory, no offer for steering). `troupe doctor` says whether it is on.",
          default: false,
          scope: :user,
          field: :local_only
        ),
        spec(
          "ui",
          {:object,
           [
             spec(
               "theme",
               :string,
               "The palette the desktop app and the terminal UI draw in: `afterglow`, `signal`, `footlight` or `limelight`. One a client does not know reads as `afterglow`.",
               default: "afterglow",
               label: "theme"
             ),
             spec(
               "blink",
               :boolean,
               "What waits on you blinks: the terminal UI's mark and border of a window that needs you. Off holds them lit.",
               default: true,
               label: "blink"
             ),
             spec("mode", {:enum, ~w(system light dark)}, "Light or dark in the desktop app, or `system` to follow the computer.",
               default: "system",
               label: "light or dark"
             ),
             spec(
               "notifications",
               :boolean,
               "The desktop app says when a session nobody is reading finishes a turn or waits for you. " <>
                 "Off until a person turns it on, which is when the browser or the system is asked.",
               default: false,
               label: "notifications"
             )
           ]},
          "What follows a person from one client to the other. The daemon keeps it and acts on none of it."
        ),
        spec(
          "transcript",
          {:object,
           [
             spec(
               "detail",
               {:enum, ~w(quiet tools everything)},
               "How much of a turn the clients draw open: `quiet`, its answer with its working one strip above it; " <>
                 "`tools`, its tool calls open and its reasoning collapsed; `everything`, nothing collapsed. " <>
                 "A failed call, an approval, a question and what follows a budget stop are open at every level. " <>
                 "`/detail` changes it for one session.",
               default: "quiet",
               label: "transcript detail"
             )
           ]},
          "How the clients draw a transcript. The daemon keeps it and acts on none of it."
        )
      ])
    ]
    |> List.flatten()
  end

  defp group(name, specs), do: Enum.map(specs, &Map.put(&1, :group, name))

  defp spec(key, type, doc, opts \\ []) do
    %{
      key: key,
      type: type,
      doc: doc,
      default: Keyword.get(opts, :default),
      scope: Keyword.get(opts, :scope, :any),
      secret: Keyword.get(opts, :secret, false),
      field: Keyword.get(opts, :field),
      group: nil,
      label: Keyword.get(opts, :label),
      enforce: Keyword.get(opts, :enforce)
    }
  end

  @aliases [
    {["model"], ["models", "default"]},
    {["small_model"], ["models", "cheap"]},
    {["expensive_model"], ["models", "expensive"]},
    {["windows"], ["models", "windows"]},
    {["models", "small"], ["models", "cheap"]},
    {["auth_token"], ["api_key"]},
    {["providers", :name, "auth_token"], ["providers", :name, "api_key"]}
  ]

  # -- reading the table ----------------------------------------------------------

  @doc "The version of the format this Troupe reads and writes."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "The schema's `$id`, which is also what a written file's header points an editor at."
  @spec id() :: String.t()
  def id, do: @id

  @doc "Every top-level key, in the order the reference lists them."
  @spec keys() :: [spec()]
  def keys, do: table()

  @doc """
  The old spellings, as `{old, new}` paths. `:name` stands for any provider's name. An
  `auth_token` is the key with `auth: bearer`.
  """
  @spec aliases() :: [{[String.t() | :name], [String.t() | :name]}]
  def aliases, do: @aliases

  @doc "The spec at a path, or `nil`: a name under a map stands for any name."
  @spec at([String.t()]) :: spec() | nil
  def at([key | rest]) do
    case Enum.find(table(), &(&1.key == key)) do
      nil -> nil
      spec -> descend(spec, rest, spec.secret)
    end
  end

  def at([]), do: nil

  defp descend(spec, [], secret?), do: %{spec | secret: spec.secret or secret?}

  defp descend(%{type: {:object, children}}, [key | rest], secret?) do
    case Enum.find(children, &(&1.key == key)) do
      nil -> nil
      child -> descend(child, rest, secret? or child.secret)
    end
  end

  defp descend(%{type: {:map, value}} = spec, [name | rest], secret?) do
    entry = %{spec | key: name, type: value, default: nil, doc: spec.doc}
    descend(entry, rest, secret?)
  end

  defp descend(_spec, _rest, _secret?), do: nil

  @doc "The spec whose struct field is `field`, with its path, or `nil`."
  @spec by_field(atom()) :: {[String.t()], spec()} | nil
  def by_field(field) do
    table()
    |> Enum.flat_map(fn
      %{type: {:object, children}} = spec -> Enum.map(children, &{[spec.key, &1.key], &1})
      spec -> [{[spec.key], spec}]
    end)
    |> Enum.find(fn {_path, spec} -> spec.field == field end)
  end

  @doc "The keys an organisation may enforce, each with what enforcing it means (Decision 869)."
  @spec enforceable() :: [{String.t(), :ceiling | :order | :fixed | :rules}]
  def enforceable, do: for(%{enforce: kind} = spec <- table(), kind != nil, do: {spec.key, kind})

  @doc """
  The keys a settings page shows, each with its path, in the reference's order: every
  key with a `label`.
  """
  @spec settings() :: [{[String.t()], spec()}]
  def settings do
    table()
    |> Enum.flat_map(fn
      %{type: {:object, children}} = spec -> Enum.map(children, &{[spec.key, &1.key], &1})
      spec -> [{[spec.key], spec}]
    end)
    |> Enum.filter(fn {_path, spec} -> spec.label end)
  end

  @doc """
  The known key nearest to an unknown one, when one is near enough to be what was
  meant: `max_tokns` is `max_tokens`, `modle` is `model`.
  """
  @spec suggest(String.t(), [String.t()]) :: String.t() | nil
  def suggest(key, known) do
    known
    |> Enum.map(&{&1, String.jaro_distance(key, &1)})
    |> Enum.filter(fn {_candidate, distance} -> distance >= 0.8 end)
    |> Enum.max_by(&elem(&1, 1), fn -> nil end)
    |> case do
      nil -> nil
      {candidate, _distance} -> candidate
    end
  end

  @doc "The names a map or object at `path` knows, for a suggestion."
  @spec known_keys([String.t()]) :: [String.t()]
  def known_keys([]), do: Enum.map(table(), & &1.key)

  def known_keys(path) do
    case at(path) do
      %{type: {:object, children}} -> Enum.map(children, & &1.key)
      _ -> []
    end
  end

  @doc """
  The boolean a YAML 1.1 word means — `yes`, `no`, `on`, `off`, `y`, `n` — or `:error`.
  YAML 1.2, which is what Troupe's parser reads, takes those as strings; a person who
  wrote `auto_approve: no` meant false, and truthiness must never read it as on.
  """
  @spec yaml11_boolean(term()) :: {:ok, boolean()} | :error
  def yaml11_boolean(value) when is_binary(value) do
    case String.downcase(value) do
      word when word in ~w(yes y on true) -> {:ok, true}
      word when word in ~w(no n off false) -> {:ok, false}
      _ -> :error
    end
  end

  def yaml11_boolean(_value), do: :error

  @doc """
  What to add to a refusal of a key's value, when there is something a person usually
  meant: the name people reach for as a provider is the gateway they talk to — `litellm`,
  `vllm` — and every one of those is `openai` with a `base_url`. Given a file's `value`,
  a name people mean another type by (`litellm`, `google`, `azure`) says which, and that
  `troupe config migrate` rewrites it.
  """
  @spec hint([String.t()], term()) :: String.t()
  def hint(path, value \\ nil)
  def hint(["provider"], value), do: type_hint(value)
  def hint(["providers", _name, "type"], value), do: type_hint(value)
  def hint(_path, _value), do: ""

  defp type_hint(value) do
    case ProviderType.rewrite(value) do
      nil ->
        "; a gateway that speaks the OpenAI API (LiteLLM, vLLM) is `openai` with its base_url"

      type ->
        "; #{value} is `#{type}` here, and `troupe config migrate` rewrites it"
    end
  end

  @doc "How a type reads in a sentence: what a value must be."
  @spec describe_type(type()) :: String.t()
  def describe_type(:string), do: "a string"
  def describe_type(:boolean), do: "true or false"
  def describe_type(:version), do: "#{@version}"
  def describe_type(:effort), do: "an effort level such as medium, or a number of tokens"
  def describe_type(:fraction), do: "a number above 0 and at most 1"
  def describe_type(:price), do: "a number, 0 or more"
  def describe_type(:rule), do: "a rule such as shell(git push)"
  def describe_type({:integer, 0}), do: "a whole number, 0 or more"
  def describe_type({:integer, min}), do: "a whole number, at least #{min}"
  def describe_type({:enum, values}), do: "one of #{Enum.join(values, ", ")}"
  def describe_type({:list, item}), do: "a list of #{plural(item)}"
  def describe_type({:map, _value}), do: "a map of names to settings"
  def describe_type({:object, _children}), do: "a map of settings"

  defp plural(:string), do: "strings"
  defp plural(:rule), do: "rules, such as shell(git push)"
  defp plural(other), do: describe_type(other)

  # -- the JSON Schema ------------------------------------------------------------

  @doc """
  The JSON Schema document for a config file. Every property also takes `null`, which
  in a file removes what a lower layer set (RFC 7396). Keys starting with `x-` are
  always allowed.
  """
  @spec json_schema() :: Jason.OrderedObject.t()
  def json_schema do
    ordered([
      {"$schema", "https://json-schema.org/draft/2020-12/schema"},
      {"$id", @id},
      {"title", "Troupe config.yaml, version #{@version}"},
      {"description",
       "The user's config.yaml, a project's .troupe/config.yaml and .troupe/config.local.yaml. " <>
         "Generated from Troupe.Config.Schema by mix troupe.config.schema; do not edit."},
      {"type", "object"},
      {"properties", properties(table() ++ alias_specs())},
      {"patternProperties", ordered([{"^x-", ordered([])}])},
      {"additionalProperties", false}
    ])
  end

  # The old spellings are in the schema, marked deprecated, so an editor says so rather
  # than calling a file that still loads invalid.
  defp alias_specs do
    for {[old], new} <- @aliases do
      target = at(new)

      %{
        target
        | key: old,
          doc: "Old spelling of #{Enum.join(new, ".")}" <> if(old == "auth_token", do: " with auth: bearer.", else: "."),
          default: nil,
          group: :deprecated
      }
    end
  end

  defp properties(specs), do: ordered(Enum.map(specs, &{&1.key, property(&1)}))

  defp property(spec) do
    base = [{"description", description(spec)}]

    base =
      if spec.default != nil and not is_map(spec.default) and spec.default != [],
        do: base ++ [{"default", spec.default}],
        else: base

    base = if spec.group == :deprecated, do: base ++ [{"deprecated", true}], else: base
    ordered(base ++ json_type(spec.type, spec))
  end

  defp description(spec), do: scoped(spec) <> enforced(spec)

  defp scoped(%{scope: :trusted} = spec),
    do: spec.doc <> " Read from a project's file only in a trusted workspace."

  defp scoped(%{scope: :user} = spec), do: spec.doc <> " Read only from the user's config.yaml."
  defp scoped(spec), do: spec.doc

  defp enforced(%{enforce: nil}), do: ""

  defp enforced(%{enforce: :rules}),
    do: " An organisation may add rules of its own, and none of its rules is loosened by one here."
  defp enforced(%{enforce: _kind}), do: " An organisation may enforce it, and nothing on this machine then goes past it."

  defp json_type(:string, _spec), do: [{"type", ["string", "null"]}]
  defp json_type(:boolean, _spec), do: [{"type", ["boolean", "null"]}]
  defp json_type(:version, _spec), do: [{"type", ["integer", "null"]}, {"minimum", 1}, {"maximum", @version}]
  defp json_type(:effort, _spec), do: [{"type", ["string", "integer", "null"]}]

  defp json_type(:fraction, _spec),
    do: [{"type", ["number", "null"]}, {"exclusiveMinimum", 0}, {"maximum", 1}]

  defp json_type(:price, _spec), do: [{"type", ["number", "null"]}, {"minimum", 0}]
  defp json_type(:rule, _spec), do: [{"type", "string"}, {"pattern", "^\\s*[^()\\s]+(\\(.*\\))?\\s*$"}]

  defp json_type({:integer, min}, _spec), do: [{"type", ["integer", "null"]}, {"minimum", min}]
  defp json_type({:enum, values}, _spec), do: [{"enum", values ++ [nil]}]

  defp json_type({:list, item}, _spec),
    do: [{"type", ["array", "null"]}, {"items", ordered(json_type(item, nil))}]

  defp json_type({:map, value}, _spec) do
    [
      {"type", ["object", "null"]},
      {"additionalProperties", ordered(value_schema(value))}
    ]
  end

  defp json_type({:object, children}, _spec) do
    [
      {"type", ["object", "null"]},
      {"properties", properties(children ++ child_aliases(children))},
      {"patternProperties", ordered([{"^x-", ordered([])}])},
      {"additionalProperties", false}
    ]
  end

  # A map's values are what the entries are; `null` removes one.
  defp value_schema({:object, _} = type), do: json_type(type, nil)
  defp value_schema(type), do: json_type(type, nil)

  # `models.small` and a provider's `auth_token`, deprecated beside what replaced them.
  defp child_aliases(children) do
    keys = Enum.map(children, & &1.key)

    cond do
      "cheap" in keys ->
        [%{Enum.find(children, &(&1.key == "cheap")) | key: "small", doc: "Old spelling of models.cheap.", default: nil, group: :deprecated}]

      "type" in keys and "api_key" in keys ->
        [
          %{Enum.find(children, &(&1.key == "api_key")) | key: "auth_token", doc: "Old spelling of api_key with auth: bearer.", default: nil, group: :deprecated}
        ]

      true ->
        []
    end
  end

  defp ordered(pairs), do: Jason.OrderedObject.new(pairs)

  # -- the reference --------------------------------------------------------------

  @doc """
  The key reference as Markdown: one table per group, each key with its type, default,
  who may set it, the name a settings page shows it by, and what it does. What
  `docs/user/configuration.md` carries between its generated markers.
  """
  @spec reference() :: String.t()
  def reference do
    table()
    |> Enum.chunk_by(& &1.group)
    |> Enum.map_join("\n", fn [first | _] = specs ->
      rows = Enum.flat_map(specs, &rows([], &1))

      "### #{first.group}\n\n| Key | Type | Default | Set by | Shown as | What it does |\n|---|---|---|---|---|---|\n" <>
        Enum.map_join(rows, "", &(&1 <> "\n"))
    end)
  end

  # A key under a gated one is gated with it: `providers.<name>.base_url` is as trusted
  # as `providers`.
  defp rows(prefix, %{type: {:object, children}} = spec) do
    path = prefix ++ [spec.key]
    [row(path, spec)] ++ Enum.flat_map(children, &rows(path, inherit(&1, spec)))
  end

  defp rows(prefix, %{type: {:map, {:object, children}}} = spec) do
    path = prefix ++ [spec.key, if(spec.key in ["models", "prices"], do: "<model>", else: "<name>")]
    [row(prefix ++ [spec.key], spec)] ++ Enum.flat_map(children, &rows(path, inherit(&1, spec)))
  end

  defp rows(prefix, spec), do: [row(prefix ++ [spec.key], spec)]

  defp inherit(child, %{scope: :any}), do: child
  defp inherit(child, parent), do: %{child | scope: parent.scope}

  defp row(path, spec) do
    shown = if spec.label, do: spec.label, else: ""

    "| `#{Enum.join(path, ".")}` | #{short_type(spec.type)} | #{show_default(spec)} | #{who(spec)} | #{shown} | #{spec.doc} |"
  end

  defp short_type(:string), do: "string"
  defp short_type(:boolean), do: "boolean"
  defp short_type(:version), do: "integer"
  defp short_type(:effort), do: "string or integer"
  defp short_type(:fraction), do: "number, 0 to 1"
  defp short_type(:price), do: "number ≥ 0"
  defp short_type({:integer, 0}), do: "integer ≥ 0"
  defp short_type({:integer, min}), do: "integer ≥ #{min}"
  defp short_type({:enum, values}), do: Enum.map_join(values, " \\| ", &"`#{&1}`")
  defp short_type({:list, :string}), do: "list of strings"
  defp short_type({:list, :rule}), do: "list of rules"
  defp short_type({:map, {:object, _}}), do: "map of name to settings"
  defp short_type({:map, value}), do: "map of name to #{short_type(value)}"
  defp short_type({:object, _}), do: "settings"

  defp show_default(%{default: nil}), do: ""
  defp show_default(%{default: value}) when value == %{} or value == [], do: ""
  defp show_default(%{default: value}) when is_binary(value), do: "`#{value}`"
  defp show_default(%{default: value}), do: "`#{inspect(value)}`"

  defp who(spec), do: who_scope(spec) <> who_enforce(spec)

  defp who_scope(%{scope: :trusted}), do: "user; project if trusted"
  defp who_scope(%{scope: :user}), do: "user file only"
  defp who_scope(_spec), do: "any"

  defp who_enforce(%{enforce: nil}), do: ""
  defp who_enforce(%{enforce: :rules}), do: "; an organisation may add to"
  defp who_enforce(%{enforce: _kind}), do: "; an organisation may enforce"
end
