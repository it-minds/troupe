defmodule Troupe.Plane.Admin.SessionAccess do
  @moduledoc """
  Which tools one session can reach, each with a verdict and the seven layers that decided
  it, as of its last turn or now (`admin.session.access`); and the same for many sessions
  against one server, with the exceptions first (`admin.access.check`). `Troupe.Plane.Admin`
  checks who is asking and delegates here.

  **Composed on the plane, from what it hands a pod.** An administrator's question, "can
  this session use that tool, and why?", is answered by seven things the console showed in
  seven places and never put together: the toolkit (the bundle) the session's pod loaded,
  the server's tool list in it, whether the pod may reach the server's host, whose identity
  the server sees, the agent's own permission for the tool, the profile's rules, and
  whether the session is sensitive. This module reads each from the source the activation
  reads it from (`Troupe.Plane.ProfileView`'s offering helpers, the bundle,
  `Troupe.Plane.Fleet.Extends.rules/1`, the profile's `mcpIdentities` and `sensitive`, the
  hosts `Troupe.WorkerProfile.egress_destinations/1` gives the operator) and judges them as
  the pod's gate does (`Troupe.Tools`): the agent's `deny` refuses; a rule's `deny` refuses,
  its `ask` asks, its `allow` runs a call the agent would have asked about; the profile's
  sensitive `deny` refuses once the session is sensitive. A client that composed this itself
  would say what the bundle says rather than what the plane enforces, and would have to copy
  the gate to say it. The plane does not depend on the harness, so the part of the gate that
  judges a tool whole, without a call, is written here: which rule covers a tool, the most
  specific within one profile's rules, the strictest across them.

  **Two readings.** `last_turn` reads the toolkit version and hash the session's last turn
  ran with, from the per-turn record on its row; where the row carries none (a session that
  has not run, or a plane that keeps no record) it answers as `now` and says so in `reason`.
  `now` reads the toolkit the session would load if it woke: its pinned version while that is
  live, else the channel's current one, as the activation resolves it. In both readings the
  profile, its rules, its identities and its reach are as they stand, since the plane keeps
  no history of a profile; the answer names the profile's generation and the time of reading
  so an export says what it was read from.

  **Nothing of the session's content.** The answer carries the session's id, title, owner,
  agent and sensitive mark, and what the plane decides for it: no prompt, no transcript, no
  document. Administrators cannot read sessions, and this read keeps that.

  **No person's own rules apply.** A session on a pod reads no file of the person's: its
  configuration is its profile's. The organisation's enforced rules are for people's own
  computers, and a pod reads none of them either. Layer 6 says so in words rather than leaving
  a reader to wonder what else might narrow the answer.

  **Tools the toolkit does not list.** A server whose entry says `tools: all` offers whatever
  it answers to `tools/list`, which the plane learns only by calling it from a pod
  (`admin.mcp.call` without a tool). A read calls no pod, so such a server is in `servers`
  with `listed: false`, and its only tool rows are the tools a rule or the agent names
  outright. A named tool that a server's list leaves out has a row too, refused at the
  second layer: a rule written for it is seen to be idle rather than left to look live.
  """

  alias Troupe.Plane.{Bundles, ClusterPolicy, Fleet, Harness, Identity, Names, ProfileView}
  alias Troupe.Plane.Fleet.Extends
  alias Troupe.Plane.Sessions.{Sensitive, Session}
  alias Troupe.Policy
  alias Troupe.Protocol.{AgentCheck, AgentDefinition, Error, Glob, PermissionRule}
  alias Troupe.WorkerProfile
  alias Troupe.WorkerProfile.Reach

  @as_of ~w(last_turn now)
  @built_in "built_in"

  # The seven layers, in the order the trace shows them and the gate judges them.
  @layers ~w(toolkit_server toolkit_tools reach identity agent rules sensitive)

  # `deny` beats `ask` beats `allow`, as across a configuration's files.
  @strictness %{deny: 2, ask: 1, allow: 0}

  @doc "The two readings a caller may ask for."
  @spec as_of_words() :: [String.t()]
  def as_of_words, do: @as_of

  @doc "The word for the harness's own tools, where a server's name would go."
  @spec built_in() :: String.t()
  def built_in, do: @built_in

  # -- one session -------------------------------------------------------------------

  @doc """
  Every tool `session` could reach as the agent it runs as, the harness's built-ins and
  each MCP server's listed tools, with a verdict and its seven layers; `as_of` is
  `last_turn` (the default) or `now`.
  """
  @spec session(Session.t(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def session(%Session{} = session, as_of) do
    with {:ok, as_of} <- as_of(as_of),
         {:ok, reading} <- reading(session, as_of) do
      {:ok, compose(reading)}
    end
  end

  defp compose(reading) do
    judged = Enum.flat_map(reading.servers, &server_rows(reading, &1)) ++ built_in_rows(reading)
    rows = Enum.map(judged, & &1.row)
    counts = Enum.frequencies_by(rows, & &1["verdict"])

    %{
      "session_id" => reading.session.id,
      "agent" => reading.agent,
      "as_of" => reading.as_of,
      "reason" => reading.reason,
      "read" => read_block(reading),
      "sensitive" => sensitive_block(reading, judged),
      "summary" => %{
        "servers" => Enum.count(reading.servers, & &1.offered?),
        "allowed" => Map.get(counts, "allowed", 0),
        "ask" => Map.get(counts, "ask", 0),
        "refused" => Map.get(counts, "refused", 0)
      },
      "servers" => Enum.map(reading.servers, &server_json/1),
      "tools" => rows,
      "own_rules" => "none_on_platform"
    }
  end

  defp server_rows(reading, server),
    do: Enum.map(tools_of(reading, server), &judge(reading, server, &1))

  # The tools a server has rows for: the toolkit's list, and a tool the profile's rules or
  # the agent name outright (`mcp(server.tool)`, `mcp.server.tool`) that the list leaves
  # out, so a rule written for a tool the toolkit does not let through is seen refused
  # rather than silently idle. A server listing none by name has rows for the named only.
  defp tools_of(reading, %{name: name, tools: tools}) do
    listed = if is_list(tools), do: tools, else: []
    Enum.uniq(listed ++ named_tools(reading, name))
  end

  defp named_tools(reading, server) do
    from_rules =
      for %{tool: "mcp", pattern: pattern} when is_binary(pattern) <- reading.rules ++ reading.sensitive_deny,
          [^server, tool] <- [String.split(pattern, ".", parts: 2)],
          not String.contains?(tool, ["*", "?"]),
          do: tool

    from_agent =
      case reading.definition do
        {%{tools: tools, permissions: permissions}, _from} ->
          names = Map.keys(permissions) ++ if(is_list(tools), do: tools, else: [])

          for "mcp." <> rest <- names,
              [^server, tool] <- [String.split(rest, ".", parts: 2)],
              do: tool

        _none ->
          []
      end

    Enum.uniq(from_rules ++ from_agent)
  end

  defp built_in_rows(reading),
    do: Enum.map(AgentCheck.harness_tools(), &judge(reading, nil, &1))

  defp server_json(server) do
    %{
      "server" => server.name,
      "host" => server.host,
      "credential" => Atom.to_string(server.credential_mode),
      "offered" => server.offered?,
      "why" => server.why,
      "tools" => if(is_list(server.tools), do: server.tools, else: "all"),
      "listed" => is_list(server.tools)
    }
  end

  defp read_block(reading) do
    %{
      "toolkit" => reading.toolkit,
      "profile" => %{
        "name" => reading.profile.name,
        "generation" => reading.profile.resource_generation,
        "updated_at" => iso(reading.profile.updated_at)
      },
      "at" => iso(reading.at)
    }
  end

  defp sensitive_block(reading, judged) do
    mark = Sensitive.json(reading.session) || %{}

    %{
      "now" => reading.sensitive?,
      "since" => mark["at"],
      "by" => mark["by"],
      "how" => mark["how"],
      "refused_once" => for(%{refused_once?: true, row: row} <- judged, do: name_of(row))
    }
  end

  defp name_of(%{"server" => @built_in, "tool" => tool}), do: tool
  defp name_of(%{"server" => server, "tool" => tool}), do: server <> "." <> tool

  # -- many sessions -----------------------------------------------------------------

  @doc """
  One row per session with each of `server`'s tools and its verdict (`built_in` for the
  harness's own), the exceptions first: sessions behind the current toolkit, sensitive ones,
  and those whose answer differs from the profile's plain one (its default agent on the
  current toolkit, no grant narrowing, not sensitive), each with why. A session the plane
  cannot compose for (a private one, a profile it has no record of) is named in `unread`
  with the reason and left out of the rows.
  """
  @spec check([Session.t()], String.t(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def check(sessions, server, as_of) when is_binary(server) and server != "" do
    with {:ok, as_of} <- as_of(as_of) do
      {readings, unread} = readings(sessions, as_of)
      tools = columns(readings, server)
      rows = Enum.map(readings, &check_row(&1, server, tools))
      plain = plain_answers(readings, server, tools)

      {:ok,
       %{
         "server" => server,
         "as_of" => as_of,
         "tools" => tools,
         "tools_listed" => tools_listed?(readings, server),
         "answer" => answer(server, tools, rows),
         "exceptions" => exceptions(server, readings, rows, plain),
         "sessions" => Names.decorate(rows, [{"owner", "owner_name"}]),
         "unread" => unread,
         "read" => %{"at" => iso(DateTime.utc_now()), "profiles" => profiles_read(readings)}
       }}
    end
  end

  def check(_sessions, server, _as_of) do
    {:error,
     Error.new(:invalid_params, %{
       field: "server",
       reason: "server is one of the toolkit's MCP servers by name, or built_in",
       server: server
     })}
  end

  # The readings in the sessions' order, and the sessions the plane could not read, with why.
  defp readings(sessions, as_of) do
    {read, unread} =
      Enum.reduce(sessions, {[], []}, fn session, {read, unread} ->
        case reading(session, as_of) do
          {:ok, reading} -> {[reading | read], unread}
          {:error, error} -> {read, [%{"session_id" => session.id, "reason" => refusal(error)} | unread]}
        end
      end)

    {Enum.reverse(read), Enum.reverse(unread)}
  end

  defp refusal(%Error{data: %{reason: reason}}) when is_binary(reason), do: reason
  defp refusal(%Error{message: message}), do: message

  # The tools the matrix has columns for: every tool the sessions' toolkits list for the
  # server, in the order first seen, so a session on an older version that listed one more
  # still has its column; the harness's own list for `built_in`.
  defp columns(_readings, @built_in), do: AgentCheck.harness_tools()

  defp columns(readings, server) do
    readings
    |> Enum.flat_map(fn reading ->
      case server_entry(reading, server) do
        nil -> []
        entry -> tools_of(reading, entry)
      end
    end)
    |> Enum.uniq()
  end

  defp tools_listed?(_readings, @built_in), do: true

  defp tools_listed?(readings, server) do
    Enum.all?(readings, fn reading ->
      case server_entry(reading, server) do
        %{tools: tools} -> is_list(tools)
        nil -> true
      end
    end)
  end

  defp server_entry(reading, server), do: Enum.find(reading.servers, &(&1.name == server))

  # The server a row is judged against: none for the built-ins, the toolkit's entry, or a
  # stand-in for a server the toolkit does not carry, which the first layer refuses.
  defp entry_for(_reading, @built_in), do: nil
  defp entry_for(reading, server), do: server_entry(reading, server) || missing_server(server)

  defp missing_server(server) do
    %{
      name: server,
      url: nil,
      host: nil,
      credential_mode: :profile,
      permission: :ask,
      tools: [],
      offered?: false,
      why: "not_in_toolkit",
      in_toolkit?: false,
      version: nil,
      identity: nil
    }
  end

  defp check_row(reading, server, tools) do
    entry = entry_for(reading, server)

    %{
      "session_id" => reading.session.id,
      "title" => reading.session.title,
      "owner" => reading.session.owner_subject,
      "profile" => reading.profile.name,
      "agent" => reading.agent,
      "as_of" => reading.as_of,
      "reason" => reading.reason,
      "toolkit" => standing(reading),
      "sensitive" => reading.sensitive?,
      "verdicts" => Enum.map(tools, &judge(reading, entry, &1).row["verdict"])
    }
  end

  # Where the session's toolkit stands against its channel's current version: `current`,
  # `behind`, or `unknown` where the channel has nothing published to compare with.
  defp standing(%{toolkit: nil}), do: nil

  defp standing(%{toolkit: toolkit, current: current}) do
    standing =
      cond do
        is_nil(current) -> "unknown"
        toolkit["version"] < current.version -> "behind"
        true -> "current"
      end

    %{"version" => toolkit["version"], "hash" => toolkit["hash"], "standing" => standing}
  end

  defp profiles_read(readings) do
    readings
    |> Enum.uniq_by(& &1.profile.name)
    |> Enum.map(fn reading ->
      %{
        "name" => reading.profile.name,
        "generation" => reading.profile.resource_generation,
        "updated_at" => iso(reading.profile.updated_at),
        "channel" => reading.channel,
        "current_version" => reading.current && reading.current.version,
        "current_hash" => reading.current && reading.current.hash
      }
    end)
  end

  # The sentence over the matrix: how many sessions, and of the server's tools how many are
  # allowed for every one of them, ask in at least one, and are refused in at least one.
  defp answer(server, [], rows) when server != @built_in do
    "#{length(rows)} sessions; the toolkit does not list #{server}'s tools and no rule or " <>
      "agent names one, so there is no tool to judge: a test call from a pod " <>
      "(admin.mcp.call without a tool) lists them"
  end

  defp answer(server, tools, rows) do
    columns = rows |> Enum.map(& &1["verdicts"]) |> Enum.zip() |> Enum.map(&Tuple.to_list/1)
    everywhere = Enum.count(columns, &Enum.all?(&1, fn verdict -> verdict == "allowed" end))
    asks = Enum.count(columns, &("ask" in &1))
    refused = Enum.count(columns, &("refused" in &1))

    what =
      if server == @built_in,
        do: "the harness's #{length(tools)} built-in tools",
        else: "#{server}'s #{length(tools)} tools"

    "#{length(rows)} sessions; of #{what}, #{everywhere} allowed for every session, " <>
      "#{asks} ask a person first in at least one, #{refused} refused in at least one"
  end

  # -- exceptions ----------------------------------------------------------------------

  defp exceptions(server, readings, rows, plain) do
    behind(readings) ++ sensitive_exception(server, readings) ++ differs(readings, rows, plain)
  end

  defp behind(readings) do
    case Enum.filter(readings, &(standing(&1)["standing"] == "behind")) do
      [] ->
        []

      behind ->
        versions = behind |> Enum.map(& &1.toolkit["version"]) |> Enum.uniq() |> Enum.sort()
        current = behind |> Enum.map(& &1.current.version) |> Enum.uniq() |> Enum.sort()
        ran = if Enum.any?(behind, &(&1.as_of == "last_turn")), do: "last ran on", else: "would wake on"

        [
          %{
            "kind" => "behind",
            "text" =>
              "#{count(behind, "session")} #{ran} toolkit #{versions(versions)}, behind the " <>
                "current #{versions(current)}; a pinned session moves at its next wake once " <>
                "its version is retired or its owner raises it",
            "session_ids" => Enum.map(behind, & &1.session.id)
          }
        ]
    end
  end

  defp sensitive_exception(server, readings) do
    case Enum.filter(readings, & &1.sensitive?) do
      [] ->
        []

      sensitive ->
        effect =
          case refused_once(server, sensitive) do
            [] -> "no tool of #{named(server)} is refused once a session is sensitive"
            tools -> "#{named(server)}'s #{Enum.join(tools, ", ")} refused for them"
          end

        [
          %{
            "kind" => "sensitive",
            "text" => "#{count(sensitive, "session")} sensitive; #{effect}",
            "session_ids" => Enum.map(sensitive, & &1.session.id)
          }
        ]
    end
  end

  defp named(@built_in), do: "the harness's built-in tools"
  defp named(server), do: server

  # The server's tools the sensitive sessions have refused at the seventh layer, by name.
  defp refused_once(server, readings) do
    readings
    |> Enum.flat_map(fn reading ->
      entry = entry_for(reading, server)

      tools = if entry, do: tools_of(reading, entry), else: AgentCheck.harness_tools()

      for tool <- tools,
          judged = judge(reading, entry, tool),
          judged.refused_now?,
          do: tool
    end)
    |> Enum.uniq()
  end

  # The profile's plain answer for the server: a session of its default agent on the current
  # toolkit, no team's grant narrowing it, not sensitive. One per profile among the readings.
  defp plain_answers(readings, server, tools) do
    readings
    |> Enum.map(& &1.profile.name)
    |> Enum.uniq()
    |> Map.new(fn name ->
      plain = %Session{id: "plain:" <> name, profile: name, owner_subject: "nobody", kind: "team"}

      case reading(plain, "now") do
        {:ok, reading} ->
          entry = entry_for(reading, server)

          {name,
           %{
             agent: reading.agent,
             version: reading.toolkit && reading.toolkit["version"],
             verdicts: Enum.map(tools, &judge(reading, entry, &1).row["verdict"])
           }}

        {:error, _error} ->
          {name, nil}
      end
    end)
  end

  defp differs(readings, rows, plain) do
    differing =
      readings
      |> Enum.zip(rows)
      |> Enum.flat_map(fn {reading, row} -> differing(reading, row, plain[reading.profile.name]) end)

    case differing do
      [] ->
        []

      differing ->
        causes = differing |> Enum.flat_map(&elem(&1, 1)) |> Enum.frequencies() |> Enum.sort()
        said = Enum.map_join(causes, ", ", fn {cause, n} -> "#{n} #{cause}" end)

        [
          %{
            "kind" => "differs",
            "text" =>
              "#{count(differing, "session")} answered differently from the profile's plain " <>
                "answer (its default agent on the current toolkit, no grant narrowing, not " <>
                "sensitive): #{said}",
            "session_ids" => Enum.map(differing, fn {reading, _causes} -> reading.session.id end)
          }
        ]
    end
  end

  # A session whose verdicts are not its profile's plain ones, with why; none where they are,
  # or where the plain answer could not be read.
  defp differing(reading, row, %{verdicts: verdicts} = plain) when verdicts != [] do
    if row["verdicts"] == verdicts, do: [], else: [{reading, causes(reading, plain)}]
  end

  defp differing(_reading, _row, _unknown), do: []

  # Why a session's answer is not the profile's: what differs between the two readings.
  defp causes(reading, plain) do
    [
      if(reading.agent != plain.agent, do: "run as another agent (#{reading.agent})"),
      if(reading.toolkit && reading.toolkit["version"] != plain.version, do: "on another toolkit version"),
      if(reading.sensitive?, do: "sensitive"),
      if(Enum.any?(reading.servers, &(&1.why == "grant")), do: "narrowed by the team's grant")
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> ["differ for a reason the trace shows"]
      causes -> causes
    end
  end

  defp count(items, noun) do
    case length(items) do
      1 -> "1 #{noun} is"
      n -> "#{n} #{noun}s are"
    end
  end

  defp versions([one]), do: "v#{one}"
  defp versions(many), do: Enum.map_join(many, ", ", &"v#{&1}")

  # -- the reading -------------------------------------------------------------------

  defp as_of(nil), do: {:ok, "last_turn"}
  defp as_of(word) when word in @as_of, do: {:ok, word}

  defp as_of(other) do
    {:error,
     Error.new(:invalid_params, %{field: "as_of", reason: "as_of is last_turn or now", as_of: other})}
  end

  defp reading(%Session{kind: "private"} = session, _as_of) do
    {:error,
     Error.new(:invalid_params, %{
       session_id: session.id,
       reason:
         "a private session runs on its owner's computer under their own configuration, " <>
           "which the plane does not read, so it has no access the plane can compose"
     })}
  end

  defp reading(%Session{profile: name} = session, as_of) do
    case name && Fleet.get_profile(name) do
      nil ->
        {:error,
         Error.new(:unavailable, %{
           session_id: session.id,
           profile: name,
           reason: "the plane has no record of the profile #{name}, so it cannot say what sessions on it get"
         })}

      row ->
        {:ok, read(session, as_of, row)}
    end
  end

  defp read(session, as_of, row) do
    team = session.team_id && Identity.fetch_team(session.team_id)
    channel = session.bundle_channel || row.config_bundle_channel
    current = channel && Bundles.current(channel)
    {as_of, reason, bundle, toolkit} = toolkit(session, as_of, channel, current)
    parsed = bundle && Bundles.contents(bundle)
    entitlements = Identity.entitlements_for(team, row.name)
    offering = Bundles.offering_at(channel, bundle && bundle.version, entitlements, ProfileView.agent_rule(row))
    agent = session.agent || Harness.default_agent(offering.agents)
    sensitive = row.spec["sensitive"] || %{}
    identities = Map.new(List.wrap(row.spec["mcpIdentities"]), &{&1["server"], &1})

    %{
      session: session,
      as_of: as_of,
      reason: reason,
      profile: row,
      team: team,
      channel: channel,
      current: current,
      bundle: bundle,
      toolkit: toolkit,
      agent: agent,
      definition: definition(parsed, agent),
      servers: servers(parsed, offering, bundle, identities),
      rules: rules(row),
      marked_by: sensitive_rules(sensitive["markedBy"], row.name),
      sensitive_deny: sensitive_rules(sensitive["deny"], row.name),
      sensitive?: Sensitive.sensitive?(session),
      reach: reach(row),
      at: DateTime.utc_now()
    }
  end

  # The toolkit the reading is of: for `last_turn` the version the row's per-turn record
  # names, where it has one and the plane still has that version; otherwise the one the
  # session would load now, as the activation resolves it, with the reason it is not the
  # turn's. A channel with nothing published is no toolkit, and the built-ins alone.
  defp toolkit(session, "last_turn", channel, current) do
    case turn_record(session) do
      nil ->
        {as_of, _reason, bundle, toolkit} = toolkit(session, "now", channel, current)
        {as_of, "the session has no recorded turn, so this is what it would get now", bundle, toolkit}

      %{"version" => version} = record ->
        case channel && Bundles.get(channel, version) do
          nil ->
            {as_of, _reason, bundle, toolkit} = toolkit(session, "now", channel, current)

            reason =
              "toolkit v#{version}, which the last turn ran with, is no longer on the plane, " <>
                "so this is what it would get now"

            {as_of, reason, bundle, toolkit}

          bundle ->
            {"last_turn", nil, bundle, Map.put(record, "channel", channel)}
        end
    end
  end

  defp toolkit(session, "now", channel, current) do
    bundle =
      case {channel, Harness.running_version(session)} do
        {nil, _version} -> nil
        {_channel, nil} -> current
        {channel, version} -> Bundles.get(channel, version) || current
      end

    toolkit =
      bundle && %{"channel" => channel, "version" => bundle.version, "hash" => bundle.hash, "at" => nil}

    {"now", nil, bundle, toolkit}
  end

  # The per-turn toolkit record the row carries, `{version, hash, at}`: what the session's
  # last turn ran with, as its pod reported it. A row with none, or one from a plane before
  # the record, is `nil`. Keys as the row holds them, atoms or strings.
  defp turn_record(session) do
    case Map.get(session, :toolkit) do
      %{} = record ->
        version = record[:version] || record["version"]

        if is_integer(version) do
          %{
            "version" => version,
            "hash" => record[:hash] || record["hash"],
            "at" => iso(record[:at] || record["at"])
          }
        end

      _none ->
        nil
    end
  end

  # The agent's definition and where it is from: the toolkit's own under that name, else
  # Troupe's built-in, else none, which is an agent the profile's pods would not run as.
  defp definition(_parsed, nil), do: {nil, nil}

  defp definition(parsed, agent) do
    own = parsed && Enum.find(agents_of(parsed), &(&1.name == agent))

    cond do
      own -> {own.parsed, "toolkit"}
      text = Bundles.builtin_definitions()[agent] -> builtin(agent, text)
      true -> {nil, nil}
    end
  end

  defp builtin(agent, text) do
    case AgentDefinition.parse(agent, text) do
      {:ok, definition} -> {definition, "builtin"}
      {:error, _reason} -> {nil, nil}
    end
  end

  defp agents_of(%{agents: agents}), do: agents
  defp agents_of(_parsed), do: []

  # Each server the toolkit carries, with what the layers need: its host, whose credential,
  # its tool list, whether this session's grant leaves it, and the profile's identity at it.
  defp servers(nil, _offering, _bundle, _identities), do: []

  defp servers(%{mcp_servers: servers}, offering, bundle, identities) do
    for server <- servers do
      offered? = server.name in offering.mcp_servers

      %{
        name: server.name,
        url: server.url,
        host: WorkerProfile.host_of(server.url),
        credential_mode: server.credential_mode,
        permission: server.permission,
        tools: server.tools,
        offered?: offered?,
        why: if(offered?, do: nil, else: "grant"),
        in_toolkit?: true,
        version: bundle.version,
        identity: identities[server.name]
      }
    end
  end

  # The profile's rules as a pod is handed them: the chain's, each with the profile that
  # wrote it, read as the pod reads them; one it could not read is dropped, as the pod
  # drops it.
  defp rules(row) do
    for %{"action" => action, "rule" => text, "profile" => from} <- Extends.rules(row),
        {:ok, rule} <- [PermissionRule.parse(text)],
        do: Map.merge(rule, %{action: String.to_existing_atom(action), from: from})
  end

  defp sensitive_rules(texts, profile) when is_list(texts) do
    for text <- texts,
        is_binary(text),
        {:ok, rule} <- [PermissionRule.parse(text)],
        do: Map.merge(rule, %{action: :deny, from: profile})
  end

  defp sensitive_rules(_none, _profile), do: []

  # The hosts the operator lets the profile's pods reach, as it derives them from the
  # profile as it stands, less an entry that is not a pattern and so gets no rule.
  defp reach(row) do
    %{"metadata" => %{"name" => row.name}, "spec" => row.spec || %{}}
    |> WorkerProfile.from_resource()
    |> WorkerProfile.egress_destinations()
    |> Enum.filter(&Policy.pattern?/1)
  end

  # -- one tool, judged ----------------------------------------------------------------

  # A built-in tool (`server` nil), or a server's tool: its row, and what the exceptions
  # need of it beyond the row's words.
  defp judge(reading, nil, tool) do
    subject = {:built_in, tool}

    layers = [
      na("toolkit_server", "a built-in tool: no server", "harness"),
      na("toolkit_tools", "not applicable", "harness"),
      na("reach", "not applicable", "harness"),
      na("identity", "not applicable", "harness"),
      layer_agent(reading, tool, AgentCheck.default_permission(tool)),
      layer_rules(reading, subject),
      layer_sensitive(reading, subject)
    ]

    verdict(reading, @built_in, tool, subject, layers)
  end

  defp judge(reading, server, tool) do
    subject = {:mcp, server.name, tool}

    layers = [
      layer_server(reading, server),
      layer_tools(server, tool),
      layer_reach(reading, server),
      layer_identity(reading, server),
      layer_agent(reading, "mcp.#{server.name}.#{tool}", server.permission),
      layer_rules(reading, subject),
      layer_sensitive(reading, subject)
    ]

    verdict(reading, server.name, tool, subject, layers)
  end

  # 1. The server is in the toolkit, and this session's grant leaves it.
  defp layer_server(_reading, %{in_toolkit?: false, name: name}),
    do: layer("toolkit_server", "no", "#{name} is not in the toolkit", "toolkit")

  defp layer_server(%{team: team}, %{offered?: false, name: name}) do
    layer(
      "toolkit_server",
      "no",
      "the team's grant withholds #{name} from this session",
      "team #{team_name(team)}"
    )
  end

  defp layer_server(_reading, server),
    do: layer("toolkit_server", "ok", "#{server.name} at #{server.host}", "toolkit v#{server.version}")

  # 2. The toolkit's tool list for the server.
  defp layer_tools(%{in_toolkit?: false}, _tool),
    do: layer("toolkit_tools", "no", "no list: the server is not in the toolkit", "toolkit")

  defp layer_tools(%{tools: :all} = server, _tool) do
    layer(
      "toolkit_tools",
      "ok",
      "every tool #{server.name} offers; none listed by name",
      "toolkit v#{server.version}"
    )
  end

  defp layer_tools(%{tools: tools} = server, tool) do
    if tool in tools,
      do: layer("toolkit_tools", "ok", "listed", "toolkit v#{server.version}"),
      else: layer("toolkit_tools", "no", "not in the list of #{server.name}'s tools", "toolkit v#{server.version}")
  end

  # 3. The pod may reach the server's host: no address every rule refuses, the cluster
  # policy admits it, and the profile's egress names it.
  defp layer_reach(_reading, %{in_toolkit?: false}),
    do: layer("reach", "na", "not applicable", "cluster policy")

  defp layer_reach(reading, %{host: host}) do
    profile = "profile #{reading.profile.name}"

    cond do
      not is_binary(host) or host == "" ->
        layer("reach", "no", "the server's URL names no host", "toolkit")

      Reach.refused?(host) ->
        layer("reach", "no", "#{host} is a #{Reach.refusal(host)} address, which no pod may reach", "cluster policy")

      not ClusterPolicy.egress_allowed?(host) ->
        layer("reach", "no", "the cluster policy refuses #{host}", "cluster policy")

      not Enum.any?(reading.reach, &Policy.matches?(host, &1)) ->
        layer("reach", "no", "the profile's egress does not name #{host}", profile)

      true ->
        layer("reach", "ok", "the pod may reach #{host}", profile)
    end
  end

  # 4. Whose client the server sees.
  defp layer_identity(_reading, %{in_toolkit?: false}),
    do: layer("identity", "na", "not applicable", "toolkit")

  defp layer_identity(_reading, %{credential_mode: :profile} = server),
    do: layer("identity", "ok", "as the profile, with the server's own token", "toolkit v#{server.version}")

  defp layer_identity(%{session: session}, %{credential_mode: :person}) do
    layer(
      "identity",
      "ok",
      "as #{session.owner_subject}, with their own connected credential",
      "session"
    )
  end

  defp layer_identity(reading, %{credential_mode: :client_credentials, identity: nil, name: name}) do
    layer(
      "identity",
      "no",
      "the profile gives it no identity at #{name} (mcpIdentities)",
      "profile #{reading.profile.name}"
    )
  end

  defp layer_identity(reading, %{credential_mode: :client_credentials, identity: identity}) do
    tokens =
      case identity["tokenUrl"] do
        url when is_binary(url) -> " (tokens from #{WorkerProfile.host_of(url)})"
        _none -> ""
      end

    layer(
      "identity",
      "ok",
      "as the profile's own client #{identity["clientId"]}#{tokens}",
      "profile #{reading.profile.name}"
    )
  end

  # 5. The agent's own permission for the tool: its list, then its word or the tool's default.
  defp layer_agent(%{agent: nil}, _tool, _default),
    do: layer("agent", "no", "the profile offers no agent to run as", "agent")

  defp layer_agent(%{agent: agent, definition: {nil, _from}}, _tool, _default),
    do: layer("agent", "no", "#{agent} is not an agent on this profile's pods", "agent #{agent}")

  defp layer_agent(%{agent: agent, definition: {definition, _from}}, tool, default) do
    source = "agent #{agent}"

    cond do
      not allows_tool?(definition, tool) ->
        layer("agent", "no", "#{agent}'s tools list leaves #{tool} out", source)

      Map.has_key?(definition.permissions, tool) ->
        word = definition.permissions[tool]
        layer("agent", mark(word), "#{agent}: #{word}, set by the agent", source)

      true ->
        whose = if String.starts_with?(tool, "mcp."), do: "the server's default", else: "the tool's default"
        layer("agent", mark(default), "#{agent}: #{default}, #{whose}", source)
    end
  end

  # As the harness reads an agent's `tools`: every tool, or the names listed, where naming
  # `delegate` names `stop_child` with it.
  defp allows_tool?(%{tools: :all}, _tool), do: true
  defp allows_tool?(%{tools: list}, "stop_child"), do: "stop_child" in list or "delegate" in list
  defp allows_tool?(%{tools: list}, tool), do: tool in list

  defp mark(:auto), do: "ok"
  defp mark(:ask), do: "ask"
  defp mark(:deny), do: "no"

  # 6. The profile's rules, the strictest that matches holding; a rule with a pattern on a
  # built-in narrows some of its calls, which no tool-level verdict can judge, and is named.
  defp layer_rules(reading, subject) do
    narrowing = reading.rules |> Enum.filter(&narrows?(&1, subject)) |> Enum.map(& &1.text)

    case decide(reading.rules, subject) do
      nil ->
        value =
          "no rule of the profile matches; a pod reads no file of the person's, so nobody's " <>
            "own rules apply" <> narrowed(narrowing)

        layer("rules", "ok", value, "profile #{reading.profile.name}")

      %{action: :deny} = rule ->
        layer("rules", "no", "#{rule.from}: deny #{rule.text}", "profile #{rule.from}")

      %{action: :ask} = rule ->
        layer("rules", "ask", "#{rule.from}: ask #{rule.text}", "profile #{rule.from}")

      %{action: :allow} = rule ->
        layer(
          "rules",
          "ok",
          "#{rule.from}: allow #{rule.text}, so a call runs without asking" <> narrowed(narrowing),
          "profile #{rule.from}"
        )
    end
  end

  defp narrowed([]), do: ""
  defp narrowed(texts), do: "; #{Enum.join(texts, ", ")} narrows some calls"

  # 7. Whether the session is sensitive, and what the profile refuses once it is.
  defp layer_sensitive(reading, subject) do
    source = "profile #{reading.profile.name}"
    mark = Sensitive.json(reading.session)

    case {decide(reading.sensitive_deny, subject), reading.sensitive?} do
      {nil, false} ->
        layer("sensitive", "ok", "not sensitive; no effect", source)

      {nil, true} ->
        layer("sensitive", "ok", "sensitive since #{mark["at"]}; no rule refuses it", "session")

      {rule, false} ->
        layer("sensitive", "ok", "not sensitive now; refused once it is (#{rule.text})", source)

      {rule, true} ->
        layer(
          "sensitive",
          "no",
          "sensitive since #{mark["at"]} (#{mark["how"]}: #{mark["by"]}); " <>
            "#{rule.from}: deny #{rule.text} in a sensitive session",
          "session"
        )
    end
  end

  defp layer(name, mark, value, source) do
    %{
      "n" => Enum.find_index(@layers, &(&1 == name)) + 1,
      "layer" => name,
      "mark" => mark,
      "value" => value,
      "source" => source
    }
  end

  defp na(name, value, source), do: layer(name, "na", value, source)

  defp team_name(%{name: name}), do: name
  defp team_name(_none), do: "none"

  # -- the verdict -------------------------------------------------------------------

  # The strictest layer wins, judged as the gate judges a call: a `no` anywhere refuses; the
  # rules' `allow` runs a call the agent would have asked about; else an `ask` asks. Beside
  # the row, what the exceptions need: whether the tool marks the session sensitive, is
  # refused once it is, or is refused now for being so.
  defp verdict(reading, server, tool, subject, layers) do
    by_name = Map.new(layers, &{&1["layer"], &1})
    rule = decide(reading.rules, subject)
    once = decide(reading.sensitive_deny, subject)
    marks? = Enum.any?(reading.marked_by, &covers?(&1, subject))

    {verdict, decided_by} =
      case Enum.find(layers, &(&1["mark"] == "no")) do
        %{} = refused -> {"refused", refused_by(refused)}
        nil -> admitted(rule, by_name["agent"])
      end

    refused_once? = once != nil and not reading.sensitive?

    decided_by =
      decided_by
      |> suffix(verdict == "allowed" and marks?, "; marks the session sensitive")
      |> suffix(verdict != "refused" and refused_once?, "; refused once sensitive")

    %{
      row: %{
        "server" => server,
        "tool" => tool,
        "verdict" => verdict,
        "decided_by" => decided_by,
        "layers" => layers
      },
      refused_once?: refused_once?,
      refused_now?: by_name["sensitive"]["mark"] == "no"
    }
  end

  # A call no layer refuses: the rule's word where one covers the tool, else the agent's.
  defp admitted(%{action: :ask, text: text}, _agent), do: {"ask", "profile rule: ask #{text}"}
  defp admitted(%{action: :allow, text: text}, _agent), do: {"allowed", "profile rule: allow #{text}"}
  defp admitted(_rule, %{"mark" => "ask", "value" => value}), do: {"ask", "the agent asks first (#{value})"}
  defp admitted(_rule, _agent), do: {"allowed", "every layer allows"}

  defp suffix(text, true, more), do: text <> more
  defp suffix(text, false, _more), do: text

  defp refused_by(%{"layer" => "toolkit_tools"}), do: "the toolkit's tool list leaves it out"
  defp refused_by(%{"layer" => "rules", "value" => value}), do: "profile rule: " <> value
  defp refused_by(%{"layer" => "sensitive"}), do: "refused since the session turned sensitive"
  defp refused_by(%{"value" => value}), do: value

  # -- rules on a tool, judged without a call ---------------------------------------

  # What the rules say of a tool whole: of the rules that cover it, within one profile's the
  # most specific (then the stricter), across profiles the strictest. `nil` where none does.
  defp decide(rules, subject) do
    rules
    |> Enum.filter(&covers?(&1, subject))
    |> Enum.group_by(& &1.from)
    |> Enum.map(fn {_from, matching} ->
      Enum.max_by(matching, &{PermissionRule.specificity(&1), @strictness[&1.action]})
    end)
    |> Enum.max_by(&@strictness[&1.action], fn -> nil end)
  end

  # Whether a rule covers every call of a tool. An `mcp` rule with no pattern covers every
  # MCP tool; one whose pattern has no dot names a server (a glob) and covers its every
  # tool; one with a dot names `server.tool`. A rule naming a built-in with no pattern
  # covers it whole; one with a pattern covers some calls, which `narrows?/2` says.
  defp covers?(%{tool: "mcp", pattern: nil}, {:mcp, _server, _tool}), do: true

  defp covers?(%{tool: "mcp", pattern: pattern}, {:mcp, server, tool}) do
    if String.contains?(pattern, "."),
      do: glob?(pattern, server <> "." <> tool),
      else: glob?(pattern, server)
  end

  defp covers?(%{tool: tool, pattern: nil}, {:built_in, tool}), do: true
  defp covers?(_rule, _subject), do: false

  defp narrows?(%{tool: tool, pattern: pattern}, {:built_in, tool}) when is_binary(pattern), do: true
  defp narrows?(_rule, _subject), do: false

  defp glob?(pattern, text),
    do: Regex.match?(Regex.compile!("\\A" <> Glob.regex(pattern, slash: false) <> "\\z", "s"), text)

  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp iso(text) when is_binary(text), do: text
  defp iso(_none), do: nil
end
