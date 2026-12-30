defmodule Troupe.Protocol.Bundle do
  @moduledoc """
  A config bundle's content: what a profile carries besides a model and file tools.

  The plane stores and publishes one; a worker fetches, verifies and materialises one;
  the admin panel edits one. All three need the same answers — is this document
  well-formed, what is its hash, what does it contain — so those answers live here,
  where every app can see them, rather than in any one of them.

  ## Schema 1

      {"schema": 1,
       "about":       {"summary": "Reviews pull requests against the house checklist."},
       "instructions": {"base": "Cite the ticket in every change."},
       "agents":      [{"name": "pr-reviewer", "definition": "---\\nmode: primary\\n---\\nYou review…"}],
       "skills":      [{"name": "review-checklist", "description": "How we review…",
                        "agents": ["build", "pr-reviewer"],
                        "files": {"SKILL.md": "…", "checklist.md": "…"}}],
       "mcp_servers": [{"name": "jira", "url": "https://mcp.jira.example/mcp",
                        "credential_ref": "JIRA_MCP_TOKEN", "header": "authorization",
                        "timeout_ms": 30000, "permission": "ask",
                        "tools": ["search_issues", "get_issue"],
                        "about": {"summary": "The team's issue tracker",
                                  "tools": {"search_issues": "Finds issues by their words"}}}],
       "acp_agents":  [{"name": "gemini", "command": "gemini-cli",
                        "args": ["--acp"], "hash": "sha256:…"}]}

  A document with no `schema` is schema 0: the free-form map the first bundles were,
  of which only `mcp_servers` was ever read. It is accepted as exactly that, so a plane
  upgraded under a published bundle keeps working, and it is never written again.

  ## What is checked

  Names are `[a-z0-9-]`, unique per kind. An agent's definition must parse. A skill
  must have a `SKILL.md` whose frontmatter `name`, if present, is its own, and whose
  `requires`, if present, is a list of program names (`skill_requires/1`). An agent may
  only list skills the bundle has. A skill's `agents`, if present, is `"all"` or a list of
  names, and a draft (`:known_agents` given) may name only the bundle's agents and those.
  An MCP URL must be `https://`, or `http://` to a
  cluster-internal `.svc` host, and a credential reference must look like the name of
  an environment variable rather than like a secret — a value in the plane's database
  is on the forbidden list, and the check is the difference between forbidding it and
  hoping. Sizes are bounded: the whole document by what the plane's router admits,
  one skill by what a system prompt could sensibly disclose.

  A skill may carry `assets` beside `files`: a map of paths to base64, for files that are
  not text, decoded and written beside `SKILL.md`. They count against the whole document's
  limit only: the limit on a skill is on `files`, the text a model reads. A worker from
  before them ignores the key and still loads the version. `given_by` on a skill's entry is
  written by the plane alone, where the organisation's channel gave it.

  The egress check — is this host one the cluster policy lets a pod reach — is the
  caller's, because only the plane can read the policy. `validate/2` takes it as a
  function so the rule lives once.

  ## `about`, the author's words for a reader

  A document may say what its profile is for, `about: {summary}` (one sentence, the lede of
  the profile's page, at most 200 characters), and a server what it is and what each of its
  tools does, `about: {summary, tools: {name: line}}` (each at most 120). People choosing a
  profile read it; nothing that runs does, and a session is told none of it. A tool that
  `about.tools` names must be one the server's `tools` carries, or any where it says
  `"all"`, since a line for a tool a session never has describes something absent. It is
  optional and additive, so schema 1 holds it; a worker from before it refuses a document
  whose top level carries one, so a bundle says it once its pods run a Troupe that reads it.

  ## `instructions`, what every agent is told beside its own

  `instructions: {base, override}` replaces the base instruction every agent carries
  (`Troupe.Instructions.Harness`) with `base`, at most 8,192 bytes; an empty string sends
  none. A document without it leaves Troupe's own. `override: true` lets a document laid over
  another replace the one below it. A base may not hold `{env:`, which a laptop's config file
  would read as a variable. Optional and additive, as `about` is, and refused by a worker
  from before it, so a bundle says it once its pods run a Troupe that reads it.

  ## An ACP agent is an entitlement, like an agent or a skill

  `acp_agents` names a third-party coding agent the worker runs as a subprocess and speaks
  ACP to. It is in the bundle rather than in a client because of where the safety comes
  from: the worker serves its filesystem and terminal requests **through the mount table**,
  so a subprocess somebody else wrote gets the session's mounts at their modes rather than
  the pod's disk.

  Being a bundle entry is what makes it narrowable. A team's grant lists the agents, skills
  and MCP servers it may use; an ACP agent is one more kind in that list, so a team that was
  not granted one cannot name it and it is not in the session's offering. Nothing new had to
  be built for that, which is the argument for putting it here.

  `command` is what to run and `hash` is what it should be. The hash is not verified in this
  module — the worker is the only thing holding the binary — but a bundle entry without one
  would be a bundle that says *run whatever is on the path under this name*, and the whole
  point of a content-addressed bundle is that it does not say that.

  ## A skill says which agents may load it

  An agent loads the skills its own frontmatter opens (`skills: all`, or a list). A skill
  may say the other half: `"agents": "all"`, or a list of agent names, the built-in ones
  included, opens it to those agents whatever their frontmatter says (`loads?/3`). Absent,
  only the agent's own word counts. It is said on the skill because the skill is what the
  bundle ships: Troupe's own agents cannot be given a frontmatter line without a copy of
  them, and a child profile composing its chain's bundle takes the word with the skill. A
  team's grant narrows after both, as it always has.

  ## `override`, for a bundle laid over another

  A profile that extends another has one bundle in effect: its parent's, with its own
  channel's added. An entry of any kind may say `"override": true`, which is what lets it
  replace the parent's entry of the same name; without it the parent's is kept. An agent
  may say it in its definition's frontmatter instead, as it does to replace a built-in.
  The flag is the document's, so it is published with the entry and holds at every publish
  after it. Anything but `true` or `false` is refused: an `"override": "yes"` read as no
  would keep the entry its author meant to replace.
  """

  alias Troupe.Protocol.{AgentDefinition, Canonical, Glob}

  @schema 1
  @max_document_bytes 4 * 1024 * 1024
  @max_skill_bytes 512 * 1024
  @default_header "authorization"
  @default_timeout_ms 30_000
  @permissions ~w(ask auto)
  @credential_modes %{
    "profile" => :profile,
    "person" => :person,
    "client_credentials" => :client_credentials
  }
  # A slot is a name a person's key manager path is built from, so it is deliberately
  # narrower than a secret name: lowercase, and nothing that could be a path segment
  # separator or a wildcard.
  @slot_name ~r/\A[a-z][a-z0-9-]{0,63}\z/
  # In characters: the profile's sentence leads a page, a server's lines sit in a card.
  @max_profile_summary 200
  @max_server_line 120
  @max_base_bytes 8 * 1024

  @type agent :: %{name: String.t(), definition: String.t(), parsed: AgentDefinition.t()}
  @typedoc """
  One skill. `agents` is the agents it is opened to beside those whose own `skills:` opens
  it: `:all`, a list of names, or `nil` where the skill says nothing.
  """
  @type skill :: %{
          name: String.t(),
          description: String.t(),
          agents: :all | [String.t()] | nil,
          files: %{String.t() => String.t()}
        }
  @typedoc """
  One MCP server a profile's sessions may use.

  `credential_mode` says whose credential goes out with a call.

  * `:profile` — today's behaviour and the default. `credential_ref` names an
    environment variable, the operator writes a `secretKeyRef`, and every session on the
    profile reaches the server as the same service account.
  * `:person` — `credential_ref` is not a variable name but a **slot**. The value lives
    in the key manager at `troupe/people/<name>/mcp/<slot>`, under the session owner's
    name there (Decision 755), and neither the plane nor the operator ever reads it. The
    slot defaults to the server's own name.
  * `:client_credentials` — the profile's own identity, by OAuth client credentials with
    an assertion signed through the key manager (Decision 747). The bundle only marks the
    server; who the profile is there is the profile's `mcpIdentities`, because a channel
    serves several profiles and each is somebody else at the server. There is no
    `credential_ref`.

  The modes are exclusive per server, and `secret_ref` — the spelling that becomes a
  `secretRef` on the `WorkerProfile` — is refused alongside `:person` and
  `:client_credentials` at publish. A server with two credentials is a server whose
  identity depends on which code path ran.

  `acting_for: true`, on a `:client_credentials` server alone, tells the server who a turn
  is for: each call in a turn with a person or a team behind it carries an assertion the
  plane signs, naming them. Refused on any other mode, which has no system to name as `act`.
  """
  @type mcp_server :: %{
          optional(:acting_for) => boolean(),
          name: String.t(),
          url: String.t(),
          credential_ref: String.t() | nil,
          credential_mode: :profile | :person | :client_credentials,
          header: String.t(),
          timeout_ms: pos_integer(),
          permission: :ask | :auto,
          tools: :all | [String.t()],
          stores: :files | nil,
          files: :all | [String.t()],
          returns: :outside_text | nil,
          outside_text: :all | [String.t()],
          about: server_about() | nil
        }
  @typedoc "What a server is, and a line per tool, in its author's words for a reader."
  @type server_about :: %{summary: String.t() | nil, tools: %{String.t() => String.t()}}
  @typedoc """
  One third-party ACP agent a profile's sessions may delegate to.

  `command` and `args` are what the worker runs; `hash` is what the binary should be, and
  is the bundle's half of *which* agent this is. A worker that finds something else refuses
  to start it, which it can only do because the bundle said what to expect.
  """
  @type acp_agent :: %{
          name: String.t(),
          command: String.t(),
          args: [String.t()],
          hash: String.t() | nil,
          description: String.t() | nil
        }

  @typedoc """
  A document as checked. `about` is the profile's sentence where it says one, `instructions`
  the base instruction.
  """
  @type t :: %{
          optional(:acp_agents) => [acp_agent()],
          optional(:about) => %{summary: String.t()} | nil,
          optional(:instructions) => %{base: String.t(), override: boolean()} | nil,
          required(:schema) => 0 | 1,
          required(:agents) => [agent()],
          required(:skills) => [skill()],
          required(:mcp_servers) => [mcp_server()]
        }

  @type option ::
          {:egress_allowed?, (String.t() -> boolean())}
          | {:builtin_agents, [String.t()]}
          | {:known_agents, [String.t()]}

  @doc "The schema version this code writes."
  @spec schema() :: pos_integer()
  def schema, do: @schema

  @doc "The hash of a document: `sha256:` over its canonical JSON."
  @spec hash(map()) :: String.t()
  def hash(content) when is_map(content), do: Canonical.hash(content)

  @doc """
  Check a document and return its parsed form.

  Options: `:egress_allowed?`, a function of a hostname the caller answers from the
  cluster policy (absent means every host is allowed, which is right for a worker that
  is re-checking what the plane already admitted); `:builtin_agents`, the names an
  agent may not replace without `override: true`; `:known_agents`, the names besides the
  bundle's own agents a skill's `agents` may give, Troupe's built-ins, which a draft is
  held to. Without it the names are not checked, so a version published under an older
  Troupe, whose built-ins were others, is still read where it is read again.
  """
  @spec validate(map(), [option()]) :: {:ok, t()} | {:error, [String.t()]}
  def validate(content, opts \\ [])

  def validate(content, opts) when is_map(content) do
    case Map.get(content, "schema", 0) do
      0 ->
        validate_legacy(content)

      @schema ->
        validate_v1(content, opts)

      other ->
        {:error,
         [
           "schema #{inspect(other)} is not one this plane knows; the current schema is #{@schema}"
         ]}
    end
  end

  def validate(_content, _opts), do: {:error, ["a bundle is a JSON object"]}

  @doc "Counts and names, for a listing that should not decode the whole document."
  @spec summary(t()) :: map()
  def summary(%{agents: agents, skills: skills, mcp_servers: servers} = bundle) do
    %{
      "schema" => bundle.schema,
      "agents" => Enum.map(agents, & &1.name),
      "skills" => Enum.map(skills, & &1.name),
      "mcp_servers" => Enum.map(servers, & &1.name),
      "acp_agents" => bundle |> Map.get(:acp_agents, []) |> Enum.map(& &1.name)
    }
  end

  @doc """
  Each entry's definition by name, field by field, for a preview to say which field of an
  entry changed and not only which names came and went: an agent's frontmatter keys and
  its `prompt`, the text after them; a skill's description and files, and the agents it
  is opened to where it says; an MCP server's and an ACP agent's settings as checked.
  """
  @spec definitions(t()) :: %{String.t() => %{String.t() => map()}}
  def definitions(%{agents: agents, skills: skills, mcp_servers: servers} = bundle) do
    %{
      "agents" => Map.new(agents, &{&1.name, agent_fields(&1.definition)}),
      "skills" => Map.new(skills, &{&1.name, skill_fields(&1)}),
      "mcp_servers" => Map.new(servers, &{&1.name, fields(&1)}),
      "acp_agents" => bundle |> Map.get(:acp_agents, []) |> Map.new(&{&1.name, fields(&1)})
    }
  end

  defp skill_fields(skill) do
    fields = %{"description" => skill.description, "files" => skill.files}

    fields =
      case Map.get(skill, :agents) do
        nil -> fields
        agents -> Map.put(fields, "agents", word(agents))
      end

    case Map.get(skill, :assets, %{}) do
      assets when map_size(assets) == 0 -> fields
      assets -> Map.put(fields, "assets", Map.new(assets, fn {path, bytes} -> {path, digest(bytes)} end))
    end
  end

  # Enough to say a file changed, never its bytes: a diff compares this.
  defp digest(bytes) do
    hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    "#{byte_size(bytes)} bytes, sha256:#{hash}"
  end

  @doc """
  Whether an agent may load a skill: its own `skills:` opens it (`:all`, or a list naming
  it), or the skill's `agents` does (`:all`, or a list naming the agent). The one rule a
  pod loads by and the plane reports by; a team's grant narrows after it.
  """
  @spec loads?(String.t(), :all | [String.t()] | nil, %{
          required(:name) => String.t(),
          optional(:agents) => :all | [String.t()] | nil
        }) :: boolean()
  def loads?(agent, own, skill) do
    opens?(own, skill.name) or opens?(Map.get(skill, :agents), agent)
  end

  defp opens?(:all, _name), do: true
  defp opens?(list, name) when is_list(list), do: name in list
  defp opens?(_none, _name), do: false

  @doc """
  The agents a skill entry of a document opens it to, read as `validate/2` reads them:
  `:all`, a list of names, or `nil` where it says nothing or says something that is not
  one of those. Lenient, for a document already admitted: a materialised bundle's, or a
  chain's composed one.
  """
  @spec skill_agents(map()) :: :all | [String.t()] | nil
  def skill_agents(entry) when is_map(entry) do
    case parse_skill_agents(Map.get(entry, "agents")) do
      {:ok, agents} -> agents
      :error -> nil
    end
  end

  defp parse_skill_agents(nil), do: {:ok, nil}
  defp parse_skill_agents("all"), do: {:ok, :all}

  defp parse_skill_agents(list) when is_list(list) do
    if Enum.all?(list, &AgentDefinition.valid_name?/1),
      do: {:ok, Enum.uniq(list)},
      else: :error
  end

  defp parse_skill_agents(_other), do: :error

  defp agent_fields(text) do
    {frontmatter, body} = AgentDefinition.split_frontmatter(text)

    front =
      case YamlElixir.read_from_string(frontmatter) do
        {:ok, %{} = map} -> map
        _none -> %{}
      end

    Map.put(front, "prompt", body)
  end

  defp fields(entry) do
    for {key, value} <- Map.delete(entry, :name),
        into: %{},
        do: {Atom.to_string(key), word(value)}
  end

  defp word(value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  defp word(value), do: value

  @doc """
  The MCP servers in the wire shape `Troupe.MCP.Server.from_config/1` reads.

  `permission` and `tools` ride along; the worker applies them after discovery.
  """
  @spec mcp_server_configs(t()) :: [map()]
  def mcp_server_configs(%{mcp_servers: servers}) do
    Enum.map(servers, fn server ->
      %{
        "name" => server.name,
        "url" => server.url,
        "credential_ref" => server.credential_ref,
        "credential_mode" => Atom.to_string(server.credential_mode),
        "header" => server.header,
        "timeout_ms" => server.timeout_ms,
        "permission" => Atom.to_string(server.permission),
        "tools" => if(server.tools == :all, do: "all", else: server.tools)
      }
      |> put_stores(server)
      |> put_returns(server)
      |> put_acting_for(server)
    end)
  end

  # Told who a turn is for, only on a server the bundle marks so.
  defp put_acting_for(config, %{acting_for: true}), do: Map.put(config, "acting_for", true)
  defp put_acting_for(config, _server), do: config

  # Where the organisation keeps files, only on a server the bundle marks so.
  defp put_stores(config, %{stores: :files} = server) do
    files = Map.get(server, :files, :all)

    Map.merge(config, %{"stores" => "files", "files" => if(files == :all, do: "all", else: files)})
  end

  defp put_stores(config, _server), do: config

  # A server whose tools return outside text, only on one the bundle marks so.
  defp put_returns(config, %{returns: :outside_text} = server) do
    tools = Map.get(server, :outside_text, :all)

    Map.merge(config, %{
      "returns" => "outside_text",
      "outside_text" => if(tools == :all, do: "all", else: tools)
    })
  end

  defp put_returns(config, _server), do: config

  @doc """
  Write a bundle's agents and skills under `dir`: `agents/<name>.md` and
  `skills/<name>/<file>`, `instructions/base.md` where the bundle says a base, plus
  `bundle.json` with the document itself.

  Written into a scratch directory beside `dir` and renamed into place, so a reader
  never sees half a bundle; a `dir` that already exists is left alone, because a
  bundle is immutable and the directory is named by its hash.
  """
  @spec materialize(t(), map(), Path.t()) :: :ok | {:error, term()}
  def materialize(%{} = bundle, content, dir) do
    if File.dir?(dir) do
      :ok
    else
      scratch = dir <> ".tmp-" <> Integer.to_string(System.unique_integer([:positive]))

      try do
        File.mkdir_p!(Path.join(scratch, "agents"))
        File.mkdir_p!(Path.join(scratch, "skills"))

        Enum.each(bundle.agents, fn agent ->
          File.write!(Path.join([scratch, "agents", agent.name <> ".md"]), agent.definition)
        end)

        Enum.each(bundle.skills, fn skill ->
          skill_dir = Path.join([scratch, "skills", skill.name])
          File.mkdir_p!(skill_dir)

          Enum.each(Enum.concat(skill.files, Map.get(skill, :assets, %{})), fn {relative, bytes} ->
            path = Path.join(skill_dir, relative)
            File.mkdir_p!(Path.dirname(path))
            File.write!(path, bytes)
          end)
        end)

        write_base!(scratch, Map.get(bundle, :instructions))
        File.write!(Path.join(scratch, "bundle.json"), Jason.encode!(content))
        File.mkdir_p!(Path.dirname(dir))

        case File.rename(scratch, dir) do
          :ok -> :ok
          # Somebody else finished first; theirs is the same bundle by construction.
          {:error, :eexist} -> :ok
          {:error, reason} -> {:error, reason}
        end
      rescue
        e in File.Error -> {:error, e.reason}
      after
        File.rm_rf(scratch)
      end
    end
  end

  # An empty base is written as an empty file: it means none, which no file would not.
  defp write_base!(_scratch, nil), do: :ok

  defp write_base!(scratch, %{base: base}) do
    File.mkdir_p!(Path.join(scratch, "instructions"))
    File.write!(Path.join([scratch, "instructions", "base.md"]), base)
  end

  @doc """
  The base instruction of a materialised bundle's directory, or `nil` where `dir` is `nil` or
  the bundle says none of its own. Every turn of every agent reads it, which is why it is a
  small file of its own rather than a decode of `bundle.json`.
  """
  @spec base_instructions(Path.t() | nil) :: String.t() | nil
  def base_instructions(nil), do: nil

  def base_instructions(dir) do
    case File.read(Path.join([dir, "instructions", "base.md"])) do
      {:ok, base} -> base
      {:error, _reason} -> nil
    end
  end

  @typedoc "A file of a skill: how large it is, and whether it is text."
  @type size :: %{bytes: non_neg_integer(), text?: boolean()}

  @doc "The skill named, from a materialised directory: its `SKILL.md` body and its files."
  @spec read_skill(Path.t(), String.t()) ::
          {:ok, %{name: String.t(), body: String.t(), files: [String.t()], sizes: %{String.t() => size()}}}
          | {:error, :not_found}
  def read_skill(dir, name) do
    # A backslash is a separator here, as it is to the glob below, so the manifest is read
    # from the directory whose files are listed and the files are relative to it.
    read_skill_dir(Path.join([String.replace(dir, "\\", "/"), "skills", name]), name)
  end

  @doc """
  One skill from its own directory, wherever that is: the bundle's `skills/<name>`, or
  a directory a person keeps skills in (`Troupe.Skills.Local`).
  """
  @spec read_skill_dir(Path.t(), String.t()) ::
          {:ok, %{name: String.t(), body: String.t(), files: [String.t()], sizes: %{String.t() => size()}}}
          | {:error, :not_found}
  def read_skill_dir(skill_dir, name) do
    skill_dir = String.replace(skill_dir, "\\", "/")
    manifest = Path.join(skill_dir, "SKILL.md")

    with true <- AgentDefinition.valid_name?(name),
         {:ok, text} <- File.read(manifest) do
      {_frontmatter, body} = AgentDefinition.split_frontmatter(text)

      files =
        skill_dir
        |> Glob.escape()
        |> Path.join("**")
        |> Path.wildcard()
        |> Enum.filter(&File.regular?/1)
        |> Enum.map(&Path.relative_to(&1, skill_dir))
        |> Enum.sort()

      sizes = Map.new(files, &{&1, size(Path.join(skill_dir, &1))})

      {:ok, %{name: name, body: String.trim(body), files: files, sizes: sizes}}
    else
      _ -> {:error, :not_found}
    end
  end

  # How much of a file is read to say whether it is text.
  @text_probe 4096

  defp size(path) do
    bytes =
      case File.stat(path) do
        {:ok, %{size: size}} -> size
        {:error, _reason} -> 0
      end

    %{bytes: bytes, text?: text?(path, bytes)}
  end

  defp text?(path, bytes) do
    case File.open(path, [:read, :binary], &IO.binread(&1, @text_probe)) do
      {:ok, head} when is_binary(head) -> valid_head?(head, bytes > @text_probe)
      {:ok, :eof} -> true
      _unreadable -> false
    end
  end

  # A probe that stops inside a character is cut back to the last whole one, at most three
  # bytes.
  defp valid_head?(head, cut?) do
    drops = if cut?, do: 0..3, else: 0..0

    Enum.any?(drops, &String.valid?(binary_part(head, 0, byte_size(head) - &1)))
  end

  @doc """
  Name and description of every skill in a materialised directory, for a prompt, with the
  agents its entry in the directory's `bundle.json` opens it to (`skill_agents/1`), where
  it says; no `agents` where it says nothing or there is no `bundle.json` to say it. A skill
  the organisation gave says so in `given_by`.
  """
  @spec list_skills(Path.t()) :: [
          %{
            required(:name) => String.t(),
            required(:description) => String.t(),
            required(:dir) => Path.t(),
            optional(:agents) => :all | [String.t()],
            optional(:given_by) => String.t()
          }
        ]
  def list_skills(dir) do
    opened = opened_skills(dir)

    dir
    |> Path.join("skills")
    |> list_skills_in()
    |> Enum.map(fn skill -> Map.merge(skill, Map.get(opened, skill.name, %{})) end)
  end

  defp opened_skills(dir) do
    path = Path.join(String.replace(dir, "\\", "/"), "bundle.json")

    with {:ok, text} <- File.read(path),
         {:ok, %{"skills" => skills}} when is_list(skills) <- Jason.decode(text) do
      for %{"name" => name} = entry <- skills, is_binary(name), into: %{} do
        {name, said(entry)}
      end
    else
      _none -> %{}
    end
  end

  defp said(entry) do
    said =
      case skill_agents(entry) do
        nil -> %{}
        agents -> %{agents: agents}
      end

    case entry["given_by"] do
      "organisation" -> Map.put(said, :given_by, "organisation")
      _none -> said
    end
  end

  @doc """
  Every `<root>/<name>/SKILL.md` under a directory of skills, by name, with the
  description its frontmatter gives and the directory it is in. A directory whose
  name is not one a skill may have is passed over, as the plane would have refused it.
  """
  @spec list_skills_in(Path.t()) :: [%{name: String.t(), description: String.t(), dir: Path.t()}]
  def list_skills_in(root) do
    root
    |> Glob.escape()
    |> Path.join("*/SKILL.md")
    |> Path.wildcard()
    |> Enum.map(fn manifest ->
      dir = Path.dirname(manifest)
      name = Path.basename(dir)
      {frontmatter, _body} = manifest |> File.read!() |> AgentDefinition.split_frontmatter()

      description =
        case YamlElixir.read_from_string(frontmatter) do
          {:ok, %{"description" => d}} when is_binary(d) -> d
          _ -> ""
        end

      %{name: name, description: description, dir: dir}
    end)
    |> Enum.filter(&AgentDefinition.valid_name?(&1.name))
    |> Enum.sort_by(& &1.name)
  end

  @program_name ~r/\A[a-z0-9][a-z0-9+._-]{0,63}\z/

  @doc """
  The programs a skill's `SKILL.md` says its scripts need, from the frontmatter's
  `requires:` (`requires: [python3, zip]`), and beside them whatever in it is not a
  program's name: lower-case letters, digits, `+`, `.`, `_` and `-`, starting with a letter
  or a digit, as Debian names a package's programs. A name is looked for on `PATH` where a
  skill is loaded, so a path, a version or a shell word is not one. No `requires:`, or an
  empty one, needs nothing; one that is not a list is the one fault.
  """
  @spec skill_requires(String.t()) :: {[String.t()], [term()]}
  def skill_requires(text) when is_binary(text) do
    {frontmatter, _body} = AgentDefinition.split_frontmatter(text)

    case YamlElixir.read_from_string(frontmatter) do
      {:ok, %{"requires" => names}} when is_list(names) ->
        {programs, faults} = Enum.split_with(names, &program_name?/1)
        {Enum.uniq(programs), faults}

      {:ok, %{"requires" => nil}} ->
        {[], []}

      {:ok, %{"requires" => other}} ->
        {[], [other]}

      _no_requires ->
        {[], []}
    end
  end

  defp program_name?(name), do: is_binary(name) and Regex.match?(@program_name, name)

  # -- schema 0 ---------------------------------------------------------------

  defp validate_legacy(content) do
    servers = Map.get(content, "mcp_servers", [])

    with {:ok, servers} <- collect(servers, &legacy_server/1) do
      {:ok, %{schema: 0, agents: [], skills: [], mcp_servers: servers}}
    end
  end

  defp legacy_server(%{"name" => name, "url" => url} = raw)
       when is_binary(name) and is_binary(url) do
    {:ok,
     %{
       name: name,
       url: url,
       credential_ref: raw["credential_ref"] || raw["secret_ref"],
       # A schema-0 bundle predates the mode and can only mean the one that existed.
       credential_mode: :profile,
       header: raw["header"] || @default_header,
       timeout_ms: raw["timeout_ms"] || @default_timeout_ms,
       permission: :ask,
       tools: :all
     }}
  end

  defp legacy_server(other), do: {:error, "mcp server #{inspect(other)} needs a name and a url"}

  # -- schema 1 ---------------------------------------------------------------

  defp validate_v1(content, opts) do
    egress_allowed? = Keyword.get(opts, :egress_allowed?, fn _host -> true end)
    builtins = Keyword.get(opts, :builtin_agents, [])

    with :ok <- check_size(content),
         :ok <- only_known_keys(content),
         {:ok, skills} <- collect(Map.get(content, "skills", []), &skill/1),
         {:ok, agents} <- collect(Map.get(content, "agents", []), &agent(&1, skills, builtins)),
         {:ok, servers} <-
           collect(Map.get(content, "mcp_servers", []), &server(&1, egress_allowed?)),
         {:ok, acp_agents} <- collect(Map.get(content, "acp_agents", []), &acp_agent/1),
         {:ok, about} <- profile_about(Map.get(content, "about")),
         {:ok, instructions} <- instructions(Map.get(content, "instructions")),
         :ok <- unique(:agents, agents),
         :ok <- unique(:skills, skills),
         :ok <- unique(:mcp_servers, servers),
         :ok <- unique(:acp_agents, acp_agents),
         :ok <- distinct_names(agents, acp_agents),
         :ok <- skill_agents_known(skills, agents, Keyword.get(opts, :known_agents)) do
      {:ok,
       %{
         schema: @schema,
         agents: agents,
         skills: skills,
         mcp_servers: servers,
         acp_agents: acp_agents,
         about: about,
         instructions: instructions
       }}
    end
  end

  # The base instruction's section: a base, empty or not, and whether it replaces the one below.
  defp instructions(nil), do: {:ok, nil}

  defp instructions(%{} = section) do
    with :ok <- about_keys("instructions", section, ~w(base override)),
         {:ok, base} <- base_text(section["base"]),
         {:ok, override} <- base_override(Map.get(section, "override", false)) do
      {:ok, %{base: base, override: override}}
    end
  end

  defp instructions(other),
    do: {:error, ["instructions is an object with a base, not #{inspect(other)}"]}

  defp base_text(nil), do: {:error, ["instructions: base is required; an empty one sends none"]}

  defp base_text(base) when is_binary(base) do
    cond do
      byte_size(base) > @max_base_bytes ->
        {:error, ["instructions: base is at most #{@max_base_bytes} bytes"]}

      String.contains?(base, "{env:") ->
        {:error, ["instructions: base cannot hold {env:, which a config file reads as a variable"]}

      true ->
        {:ok, base}
    end
  end

  defp base_text(other), do: {:error, ["instructions: base is text, not #{inspect(other)}"]}

  defp base_override(override) when is_boolean(override), do: {:ok, override}
  defp base_override(other), do: {:error, ["instructions: override is true or false, not #{inspect(other)}"]}

  # The profile's sentence: one, and short enough to lead its page.
  defp profile_about(nil), do: {:ok, nil}

  defp profile_about(%{} = about) do
    with :ok <- about_keys("about", about, ~w(summary)),
         {:ok, summary} when is_binary(summary) <-
           line("about: summary", about["summary"], @max_profile_summary) do
      {:ok, %{summary: summary}}
    else
      {:ok, nil} -> {:error, ["about: summary is the sentence under the profile's name; say one"]}
      {:error, messages} -> {:error, messages}
    end
  end

  defp profile_about(other),
    do: {:error, ["about is an object with a summary, not #{inspect(other)}"]}

  # A server's subtitle and a line per tool it carries: a line for a tool its allowlist
  # leaves out would describe something a session never has.
  defp server_about(_name, nil, _tools), do: {:ok, nil}

  defp server_about(name, %{} = about, allowed) do
    where = "mcp server #{name}: about"

    with :ok <- about_keys(where, about, ~w(summary tools)),
         {:ok, summary} <- line("#{where}.summary", about["summary"], @max_server_line),
         {:ok, lines} <- tool_lines(where, Map.get(about, "tools") || %{}, allowed) do
      {:ok, %{summary: summary, tools: lines}}
    end
  end

  defp server_about(name, other, _tools),
    do:
      {:error,
       ["mcp server #{name}: about is an object with a summary and tools, not #{inspect(other)}"]}

  defp tool_lines(where, %{} = lines, allowed) do
    unknown =
      if allowed == :all, do: [], else: lines |> Map.keys() |> Enum.reject(&(&1 in allowed))

    if unknown == [] do
      checked_lines(where, lines)
    else
      {:error,
       [
         "#{where}.tools names #{Enum.join(Enum.sort(unknown), ", ")}, which its tools do not carry"
       ]}
    end
  end

  defp tool_lines(where, other, _allowed),
    do: {:error, ["#{where}.tools is an object of a line per tool name, not #{inspect(other)}"]}

  # Every line checked, so one publish names each that is wrong.
  defp checked_lines(where, lines) do
    checked =
      for {tool, text} <- Enum.sort(lines),
          do: {tool, line("#{where}.tools.#{tool}", text, @max_server_line)}

    case for({_tool, {:error, messages}} <- checked, do: messages) do
      [] -> {:ok, for({tool, {:ok, text}} <- checked, text != nil, into: %{}, do: {tool, text})}
      messages -> {:error, List.flatten(messages)}
    end
  end

  defp about_keys(where, about, known) do
    case Map.keys(about) -- known do
      [] -> :ok
      unknown -> {:error, ["#{where}: unknown keys: #{Enum.join(Enum.sort(unknown), ", ")}"]}
    end
  end

  # A line a person reads: text, not blank, and within its length in characters.
  defp line(_where, nil, _max), do: {:ok, nil}

  defp line(where, text, max) when is_binary(text) do
    trimmed = String.trim(text)
    length = String.length(trimmed)

    cond do
      trimmed == "" -> {:error, ["#{where} cannot be empty"]}
      length > max -> {:error, ["#{where} is #{length} characters; the most it may be is #{max}"]}
      true -> {:ok, trimmed}
    end
  end

  defp line(where, other, _max), do: {:error, ["#{where} is text, not #{inspect(other)}"]}

  defp acp_agent(%{"name" => name, "command" => command} = entry)
       when is_binary(name) and is_binary(command) do
    with true <-
           AgentDefinition.valid_name?(name) ||
             {:error, "acp_agent #{inspect(name)}: not a valid name"},
         :ok <- present(:acp_agent, name, "command", command),
         :ok <- override_ok("acp_agent", name, entry),
         {:ok, args} <- acp_args(name, Map.get(entry, "args", [])),
         :ok <- acp_hash(name, Map.get(entry, "hash")) do
      {:ok,
       %{
         name: name,
         command: command,
         args: args,
         hash: Map.get(entry, "hash"),
         description: Map.get(entry, "description")
       }}
    end
  end

  defp acp_agent(entry) do
    {:error, ["an acp_agent needs a name and a command: #{inspect(entry)}"]}
  end

  defp acp_args(name, args) when is_list(args) do
    if Enum.all?(args, &is_binary/1) do
      {:ok, args}
    else
      {:error, ["acp_agent #{name}: every argument is a string"]}
    end
  end

  defp acp_args(name, _args), do: {:error, ["acp_agent #{name}: args is a list of strings"]}

  # A hash is optional in the document and named in the error when it is wrong, because a
  # bundle that carried a malformed one would be worse than one that carried none: the
  # worker would refuse every start and the reason would be in a log nobody is reading.
  defp acp_hash(_name, nil), do: :ok

  defp acp_hash(_name, "sha256:" <> digest) when byte_size(digest) == 64, do: :ok

  defp acp_hash(name, other) do
    {:error,
     ["acp_agent #{name}: hash is `sha256:` and 64 hex characters, not #{inspect(other)}"]}
  end

  defp present(kind, name, field, value) do
    if is_binary(value) and String.trim(value) != "" do
      :ok
    else
      {:error, ["#{kind} #{name}: #{field} cannot be empty"]}
    end
  end

  # One namespace, because one name is what a model says when it delegates. Two entries
  # called `reviewer` — one a Troupe definition and one a subprocess — would make which one
  # ran depend on which list was searched first.
  defp distinct_names(agents, acp_agents) do
    clash =
      MapSet.intersection(
        MapSet.new(agents, & &1.name),
        MapSet.new(acp_agents, & &1.name)
      )

    if MapSet.size(clash) == 0 do
      :ok
    else
      {:error,
       [
         "these names are both an agent and an acp_agent: #{Enum.join(MapSet.to_list(clash), ", ")}"
       ]}
    end
  end

  # As an agent may list only skills the bundle has, a skill may open itself only to agents
  # there are: the bundle's own and the built-ins the caller names. A name that is neither
  # would open the skill to nothing, which is a typo nobody would otherwise be told of.
  defp skill_agents_known(_skills, _agents, nil), do: :ok

  defp skill_agents_known(skills, agents, known) do
    names = MapSet.new(Enum.map(agents, & &1.name) ++ known)

    errors =
      for %{agents: listed, name: skill} <- skills,
          is_list(listed),
          unknown = Enum.reject(listed, &MapSet.member?(names, &1)),
          unknown != [] do
        "skill #{skill} is opened to agents the bundle does not have and Troupe does not " <>
          "ship: #{Enum.join(unknown, ", ")}"
      end

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp check_size(content) do
    if byte_size(Jason.encode!(content)) > @max_document_bytes,
      do: {:error, ["the bundle is larger than #{@max_document_bytes} bytes"]},
      else: :ok
  end

  @known ~w(schema about instructions agents skills mcp_servers acp_agents)
  defp only_known_keys(content) do
    case Map.keys(content) -- @known do
      [] -> :ok
      unknown -> {:error, ["unknown keys: #{Enum.join(unknown, ", ")}"]}
    end
  end

  defp collect(items, fun) when is_list(items) do
    {oks, errors} =
      items
      |> Enum.map(fun)
      |> Enum.split_with(&match?({:ok, _}, &1))

    case errors do
      [] -> {:ok, Enum.map(oks, fn {:ok, v} -> v end)}
      _ -> {:error, Enum.flat_map(errors, fn {:error, e} -> List.wrap(e) end)}
    end
  end

  defp collect(other, _fun), do: {:error, ["expected a list, got #{inspect(other)}"]}

  defp unique(kind, items) do
    names = Enum.map(items, & &1.name)

    case names -- Enum.uniq(names) do
      [] -> :ok
      dups -> {:error, ["#{kind}: duplicate names #{Enum.join(Enum.uniq(dups), ", ")}"]}
    end
  end

  defp agent(%{"name" => name, "definition" => text} = raw, skills, builtins)
       when is_binary(name) and is_binary(text) do
    skill_names = Enum.map(skills, & &1.name)

    with true <-
           AgentDefinition.valid_name?(name) ||
             {:error, "agent #{inspect(name)}: not a valid name"},
         :ok <- override_ok("agent", name, raw),
         {:ok, parsed} <- parse_agent(name, text),
         :ok <- known_skills(name, parsed.skills, skill_names),
         :ok <- may_shadow(name, parsed.override, builtins) do
      {:ok, %{name: name, definition: text, parsed: parsed}}
    end
  end

  defp agent(other, _skills, _builtins),
    do: {:error, "agent #{inspect(other)} needs a name and a definition"}

  defp parse_agent(name, text) do
    case AgentDefinition.parse(name, text) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, reason} -> {:error, "agent #{name}: #{inspect(reason)}"}
    end
  end

  defp known_skills(_name, :all, _skills), do: :ok

  defp known_skills(name, listed, skills) do
    case listed -- skills do
      [] ->
        :ok

      missing ->
        {:error,
         "agent #{name} lists skills the bundle does not have: #{Enum.join(missing, ", ")}"}
    end
  end

  defp override_ok(kind, name, raw) do
    case Map.get(raw, "override") do
      flag when is_boolean(flag) or is_nil(flag) -> :ok
      other -> {:error, "#{kind} #{name}: override is true or false, not #{inspect(other)}"}
    end
  end

  defp may_shadow(name, override, builtins) do
    if name in builtins and not override,
      do: {:error, "agent #{name} replaces a built-in; say `override: true` if that is meant"},
      else: :ok
  end

  defp skill(%{"name" => name, "files" => files} = raw) when is_binary(name) and is_map(files) do
    with true <-
           AgentDefinition.valid_name?(name) ||
             {:error, "skill #{inspect(name)}: not a valid name"},
         :ok <- override_ok("skill", name, raw),
         :ok <- files_ok(name, files),
         {:ok, assets} <- assets_ok(name, files, Map.get(raw, "assets")),
         {:ok, manifest} <- Map.fetch(files, "SKILL.md") |> manifest_present(name),
         :ok <- manifest_name(name, manifest),
         :ok <- requires_ok(name, manifest),
         :ok <- skill_size(name, files),
         {:ok, agents} <- skill_agents_ok(name, Map.get(raw, "agents")) do
      {:ok,
       %{
         name: name,
         description: to_string(raw["description"] || ""),
         agents: agents,
         files: files,
         assets: assets
       }}
    end
  end

  # A reference is resolved by the plane's GitOps pass, before the document gets here; a
  # publish by hand carries its files itself.
  defp skill(%{"name" => name, "from" => _} = raw)
       when is_binary(name) and not is_map_key(raw, "files") do
    {:error, "skill #{name}: from is read from a ConfigBundle resource only; give its files"}
  end

  defp skill(other), do: {:error, "skill #{inspect(other)} needs a name and files"}

  defp skill_agents_ok(name, raw) do
    case parse_skill_agents(raw) do
      {:ok, agents} ->
        {:ok, agents}

      :error ->
        {:error, "skill #{name}: agents is \"all\" or a list of agent names, not #{inspect(raw)}"}
    end
  end

  defp manifest_present(:error, name), do: {:error, "skill #{name} has no SKILL.md"}
  defp manifest_present({:ok, text}, _name) when is_binary(text), do: {:ok, text}
  defp manifest_present(_, name), do: {:error, "skill #{name}: SKILL.md is not text"}

  defp manifest_name(name, text) do
    {frontmatter, _} = AgentDefinition.split_frontmatter(text)

    case YamlElixir.read_from_string(frontmatter) do
      {:ok, %{"name" => other}} when other != name ->
        {:error, "skill #{name}: SKILL.md says its name is #{inspect(other)}"}

      {:error, reason} ->
        {:error, "skill #{name}: SKILL.md frontmatter: #{inspect(reason)}"}

      _ ->
        :ok
    end
  end

  # Refused at publish, where an admin can mend it; a skill on a disk with the same fault is
  # loaded with a warning instead, since nobody is there to be told.
  defp requires_ok(name, text) do
    case skill_requires(text) do
      {_programs, []} ->
        :ok

      {_programs, faults} ->
        {:error,
         "skill #{name}: requires is a list of program names, such as [python3, zip]; " <>
           "not a program's name: #{Enum.map_join(faults, ", ", &inspect/1)}"}
    end
  end

  defp relative?(path) do
    is_binary(path) and path != "" and not String.starts_with?(path, "/") and
      not String.contains?(path, "\\") and
      not Enum.any?(Path.split(path), &(&1 == ".."))
  end

  # The files that are not text, decoded: base64 under a relative path that no text file has
  # and that is not a directory of one.
  defp assets_ok(_name, _files, nil), do: {:ok, %{}}

  defp assets_ok(name, files, %{} = assets) do
    paths = Map.keys(assets)
    every = paths ++ Map.keys(files)
    bad = Enum.reject(paths, &(relative?(&1) and not String.ends_with?(&1, "/")))

    cond do
      bad != [] ->
        {:error, "skill #{name}: file names must be relative: #{inspect(bad)}"}

      both = Enum.find(paths, &Map.has_key?(files, &1)) ->
        {:error, "skill #{name}: #{both} is in both files and assets"}

      under = Enum.find(every, fn path -> Enum.any?(every, &String.starts_with?(&1, path <> "/")) end) ->
        {:error, "skill #{name}: #{under} is both a file and a directory"}

      true ->
        decode_assets(name, assets)
    end
  end

  defp assets_ok(name, _files, _other),
    do: {:error, "skill #{name}: assets is a map of paths to base64"}

  defp decode_assets(name, assets) do
    Enum.reduce_while(assets, {:ok, %{}}, fn {path, encoded}, {:ok, decoded} ->
      case is_binary(encoded) && Base.decode64(encoded, ignore: :whitespace) do
        {:ok, bytes} -> {:cont, {:ok, Map.put(decoded, path, bytes)}}
        _not -> {:halt, {:error, "skill #{name}: asset #{path} is not base64"}}
      end
    end)
  end

  defp files_ok(name, files) do
    bad = files |> Map.keys() |> Enum.reject(&relative?/1)

    text = files |> Map.values() |> Enum.reject(&is_binary/1)

    cond do
      bad != [] -> {:error, "skill #{name}: file names must be relative: #{inspect(bad)}"}
      text != [] -> {:error, "skill #{name}: every file is text"}
      true -> :ok
    end
  end

  defp skill_size(name, files) do
    bytes = files |> Map.values() |> Enum.map(&byte_size/1) |> Enum.sum()

    if bytes > @max_skill_bytes,
      do:
        {:error,
         "skill #{name} is #{bytes} bytes; the most a skill may be is #{@max_skill_bytes}"},
      else: :ok
  end

  @env_name ~r/\A[A-Z][A-Z0-9_]{1,63}\z/

  defp server(%{"name" => name, "url" => url} = raw, egress_allowed?)
       when is_binary(name) and is_binary(url) do
    with true <-
           AgentDefinition.valid_name?(name) ||
             {:error, "mcp server #{inspect(name)}: not a valid name"},
         :ok <- override_ok("mcp server", name, raw),
         {:ok, host} <- url_ok(name, url),
         :ok <- egress_ok(name, host, egress_allowed?),
         {:ok, mode} <- credential_mode(name, raw["credential_mode"]),
         :ok <- one_credential(name, mode, raw),
         {:ok, ref} <- credential(name, mode, raw),
         {:ok, acting_for} <- acting_for(name, mode, raw["acting_for"]),
         {:ok, permission} <- permission(name, raw["permission"]),
         {:ok, tools} <- tools(name, raw["tools"]),
         {:ok, stores} <- stores(name, raw["stores"]),
         {:ok, files} <- file_tools(name, stores, raw["files"]),
         {:ok, returns} <- returns(name, raw["returns"]),
         {:ok, outside_text} <- outside_tools(name, returns, raw["outside_text"]),
         {:ok, about} <- server_about(name, raw["about"], tools) do
      {:ok,
       %{
         name: name,
         url: url,
         credential_ref: ref,
         credential_mode: mode,
         header: raw["header"] || @default_header,
         timeout_ms: positive(raw["timeout_ms"]) || @default_timeout_ms,
         permission: permission,
         tools: tools,
         stores: stores,
         files: files,
         returns: returns,
         outside_text: outside_text,
         about: about,
         acting_for: acting_for
       }}
    end
  end

  defp server(other, _), do: {:error, "mcp server #{inspect(other)} needs a name and a url"}

  # Whether a call in a turn says who the turn is for (`acting_for: true`). Only where the
  # profile calls the server as itself: the assertion's `act` is the system its token names,
  # and a service account's secret or a person's own credential names none.
  defp acting_for(_name, _mode, nil), do: {:ok, false}
  defp acting_for(_name, _mode, false), do: {:ok, false}
  defp acting_for(_name, :client_credentials, true), do: {:ok, true}

  defp acting_for(name, _mode, true),
    do:
      {:error,
       "mcp server #{name}: acting_for needs credential_mode client_credentials, where the " <>
         "profile calls the server as itself"}

  defp acting_for(name, _mode, other),
    do: {:error, "mcp server #{name}: acting_for is true or false, not #{inspect(other)}"}

  # Where the organisation keeps files (`stores: files`), and which of the server's tools do
  # it (`files`, by name; unset is all of them). Declared here, never guessed from a name.
  defp stores(_name, nil), do: {:ok, nil}
  defp stores(_name, "files"), do: {:ok, :files}

  defp stores(name, other),
    do: {:error, "mcp server #{name}: stores is files or unset, not #{inspect(other)}"}

  defp file_tools(_name, _stores, nil), do: {:ok, :all}

  defp file_tools(name, nil, _files),
    do:
      {:error,
       "mcp server #{name}: files names the tools that store files, and needs stores: files"}

  defp file_tools(name, :files, files) do
    if is_list(files) and files != [] and Enum.all?(files, &is_binary/1),
      do: {:ok, files},
      else: {:error, "mcp server #{name}: files is a list of the server's tool names"}
  end

  # A server whose tools return text someone outside the session wrote
  # (`returns: outside_text`), and which of its tools do (`outside_text`, by name; unset is
  # all of them). Declared here, as `stores` is.
  defp returns(_name, nil), do: {:ok, nil}
  defp returns(_name, "outside_text"), do: {:ok, :outside_text}

  defp returns(name, other),
    do: {:error, "mcp server #{name}: returns is outside_text or unset, not #{inspect(other)}"}

  defp outside_tools(_name, _returns, nil), do: {:ok, :all}

  defp outside_tools(name, nil, _tools),
    do:
      {:error,
       "mcp server #{name}: outside_text names the tools that return outside text, and needs returns: outside_text"}

  defp outside_tools(name, :outside_text, tools) do
    if is_list(tools) and tools != [] and Enum.all?(tools, &is_binary/1),
      do: {:ok, tools},
      else: {:error, "mcp server #{name}: outside_text is a list of the server's tool names"}
  end

  defp url_ok(name, url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        {:ok, host}

      %URI{scheme: "http", host: host} when is_binary(host) ->
        if String.ends_with?(host, ".svc") or String.contains?(host, ".svc."),
          do: {:ok, host},
          else: {:error, "mcp server #{name}: #{url} is plain http to a host outside the cluster"}

      _ ->
        {:error, "mcp server #{name}: #{inspect(url)} is not an https URL"}
    end
  end

  defp egress_ok(name, host, allowed?) do
    if allowed?.(host),
      do: :ok,
      else:
        {:error, "mcp server #{name}: #{host} is not a host the cluster policy lets a pod reach"}
  end

  defp credential_mode(_name, nil), do: {:ok, :profile}

  defp credential_mode(name, mode) do
    case Map.fetch(@credential_modes, mode) do
      {:ok, atom} ->
        {:ok, atom}

      :error ->
        {:error,
         "mcp server #{name}: credential_mode #{inspect(mode)} is not profile, person or " <>
           "client_credentials"}
    end
  end

  # Refused at publish rather than resolved at run time. `secret_ref` is the spelling
  # that becomes a `secretRef` on the `WorkerProfile`, and a server that has one *and*
  # answers as the session's owner is a server whose identity depends on which code path
  # ran — which is not a thing to find out from a log six weeks later.
  defp one_credential(_name, :profile, _raw), do: :ok

  defp one_credential(name, :person, raw) do
    if is_nil(raw["secret_ref"]) do
      :ok
    else
      {:error,
       "mcp server #{name}: credential_mode person and secret_ref together — a server " <>
         "with two credentials is a server whose identity depends on which code path ran"}
    end
  end

  # The profile's own identity is the credential, and the profile says what it is, so
  # neither spelling of a reference has anything to name.
  defp one_credential(name, :client_credentials, raw) do
    case Enum.find(["secret_ref", "credential_ref"], &(not is_nil(raw[&1]))) do
      nil ->
        :ok

      field ->
        {:error,
         "mcp server #{name}: credential_mode client_credentials and #{field} together — " <>
           "the profile's own identity (its mcpIdentities) is the credential, and a server " <>
           "with two credentials is a server whose identity depends on which code path ran"}
    end
  end

  # In profile mode the reference is an environment variable the operator injects. In
  # person mode it is a slot in the key manager, and it defaults to the server's own
  # name, because "connect Jira as yourself" should not need a second name invented for
  # it.
  defp credential(name, :profile, raw) do
    credential_ref(name, raw["credential_ref"] || raw["secret_ref"])
  end

  defp credential(_name, :client_credentials, _raw), do: {:ok, nil}

  defp credential(name, :person, raw) do
    case raw["credential_ref"] do
      nil ->
        {:ok, name}

      slot when is_binary(slot) ->
        if Regex.match?(@slot_name, slot),
          do: {:ok, slot},
          else:
            {:error,
             "mcp server #{name}: credential_ref #{inspect(slot)} is not a slot name; in " <>
               "person mode it names a slot under the person, not an environment variable"}

      other ->
        {:error, "mcp server #{name}: credential_ref #{inspect(other)} must be a string"}
    end
  end

  defp credential_ref(_name, nil), do: {:ok, nil}

  defp credential_ref(name, ref) when is_binary(ref) do
    if Regex.match?(@env_name, ref),
      do: {:ok, ref},
      else:
        {:error,
         "mcp server #{name}: credential_ref #{inspect(String.slice(ref, 0, 8))}… is not the name of an environment variable; a secret's value does not go in a bundle"}
  end

  defp credential_ref(name, _),
    do: {:error, "mcp server #{name}: credential_ref must be a string"}

  defp permission(_name, nil), do: {:ok, :ask}
  defp permission(_name, p) when p in @permissions, do: {:ok, String.to_existing_atom(p)}

  defp permission(name, p),
    do: {:error, "mcp server #{name}: permission #{inspect(p)} is not ask or auto"}

  defp tools(_name, nil), do: {:ok, :all}
  defp tools(_name, "all"), do: {:ok, :all}

  defp tools(name, list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: {:ok, list},
      else: {:error, "mcp server #{name}: tools is a list of names"}
  end

  defp tools(name, _), do: {:error, "mcp server #{name}: tools is a list of names or \"all\""}

  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_), do: nil
end
