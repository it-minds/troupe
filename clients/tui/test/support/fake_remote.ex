defmodule Troupe.FakeRemote do
  @moduledoc """
  A Troupe Remote deployment, in this VM: discovery, a mock OIDC issuer with
  the device flow, a plane and as many workers as a test needs — all on one
  TCP listener, speaking real HTTP and real WebSocket frames so the client's
  own Mint path is what gets tested.

  It is deliberately a server rather than a stub: the interesting behaviours in
  the contract are things a stub cannot express — a connection dying mid-stream,
  a replay from a cursor, a token that expires while the socket stays up.

  ## Driving it

      {:ok, remote} = FakeRemote.start_link(sessions: [...])
      FakeRemote.url(remote)                    # the plane URL to log in to
      FakeRemote.emit(remote, sid, "llm_response", FakeRemote.said("hi"))
      FakeRemote.kill_workers(remote)           # drop every worker socket
      FakeRemote.plane(remote, :down)           # the plane stops answering
      FakeRemote.calls(remote)                  # every RPC the client made

  Everything the client should never do is observable through `calls/1`: the
  test for "browsing a dormant session makes zero activate calls" is a filter
  over that list.
  """

  use GenServer

  alias Troupe.Protocol.{ClientUpdate, Event}
  alias Troupe.Session.History

  @guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

  @type session :: %{
          id: String.t(),
          title: String.t(),
          owner: String.t(),
          team: String.t(),
          profile: String.t(),
          state: String.t(),
          status: String.t(),
          tokens: non_neg_integer(),
          cost: float(),
          updated_at: integer(),
          worker: String.t(),
          events: [map()],
          archived: boolean()
        }

  ## API

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Profiles with everything `profile.get` says, for `profiles: …`: `code`, offering two
  agents, one left out by the profile and one by the team's grant, a server as the person,
  one as the profile's own identity and one the grant does not offer; `docs`, with little
  said; and `ops`, not granted to the caller, which `profile.get` answers `not_found`.
  """
  @spec profile_fixtures() :: [map()]
  def profile_fixtures do
    [
      %{
        "name" => "code",
        "description" => "writes code",
        "health" => "ok",
        "capacity" => %{"free" => 6, "total" => 8},
        "bundle_hash" => "sha256:0123456789abcdef",
        "bundle_version" => "1.4",
        "agents" => [
          %{
            "name" => "build",
            "mode" => "primary",
            "description" => "Edits in the checkout",
            "from" => "bundle"
          },
          %{
            "name" => "plan",
            "mode" => "primary",
            "description" => "Reads and plans",
            "from" => "builtin"
          },
          %{
            "name" => "explore",
            "mode" => "subagent",
            "description" => "Searches the code",
            "from" => "builtin"
          }
        ],
        "functions" => [
          %{
            "name" => "answer",
            "description" => "Answers an AI? question about the code",
            "from" => "builtin"
          },
          %{
            "name" => "ask",
            "description" => "Answers a question across the session's branches",
            "from" => "builtin"
          }
        ],
        "excluded_agents" => [
          %{"name" => "deploy", "mode" => "primary", "from" => "bundle", "why" => "profile"},
          %{"name" => "review", "mode" => "subagent", "from" => "bundle", "why" => "grant"},
          %{"name" => "librarian", "mode" => "function", "from" => "builtin", "why" => "profile"}
        ],
        "skills" => ["changelog"],
        "rules" => [
          %{"tool" => "shell", "pattern" => "git push", "access" => "deny", "from" => "profile"},
          %{"tool" => "web_fetch", "pattern" => nil, "access" => "ask", "from" => "profile"}
        ],
        "mcp_servers" => [
          %{
            "name" => "severa",
            "host" => "severa.example.com",
            "credential_mode" => "yours",
            "permission" => "ask",
            "tools" => ["list_projects", "log_hours", "find_customer"]
          },
          %{
            "name" => "sursen",
            "host" => "sursen.internal",
            "credential_mode" => "system",
            "tools" => "all"
          },
          %{
            "name" => "jira",
            "host" => "jira.example.com",
            "credential_mode" => "profile",
            "offered" => false,
            "why" => "grant"
          }
        ],
        "egress" => ["github.com"],
        "model" => %{
          "model" => "claude-sonnet-4-5",
          "small_model" => "claude-haiku-4-5",
          "provider" => "anthropic",
          "host" => "api.anthropic.com",
          "key" => "profile"
        },
        "limits" => %{"sessions_per_pod" => 4, "max_sessions" => 3},
        "budgets" => %{"profile" => 50_000_000, "team" => 200_000_000},
        # One team of the caller's: a create needs no team named. A test of a profile two of
        # their teams may use gives it two, and the create is then refused until it names one.
        "teams" => ["core"]
      },
      %{
        "name" => "docs",
        "description" => "writes docs",
        "health" => "ok",
        "capacity" => %{"free" => 2, "total" => 2},
        "agents" => [
          %{"name" => "write", "mode" => "primary", "description" => "Writes", "from" => "bundle"}
        ]
      },
      %{
        "name" => "ops",
        "description" => "runs things",
        "health" => "ok",
        "capacity" => %{"free" => 1, "total" => 1},
        "granted" => false
      }
    ]
  end

  @doc "The plane's base URL — what `troupe login` is given."
  @spec url(pid()) :: String.t()
  def url(remote), do: GenServer.call(remote, :url)

  @doc "The user code the device flow will accept, for a test that wants to approve it."
  @spec user_code(pid()) :: String.t()
  def user_code(remote), do: GenServer.call(remote, :user_code)

  @doc "Approves the pending device-flow request, as the browser half would."
  @spec approve_device(pid()) :: :ok
  def approve_device(remote), do: GenServer.call(remote, :approve_device)

  @doc "Appends a durable event to a session's log and pushes it to every subscriber."
  @spec emit(pid(), String.t(), String.t(), map(), keyword()) :: map()
  def emit(remote, session_id, type, data \\ %{}, opts \\ []),
    do: GenServer.call(remote, {:emit, session_id, type, data, opts})

  @doc "An `llm_response`'s data for a reply that says `text`, as the worker writes one."
  @spec said(String.t()) :: map()
  def said(text), do: %{"message" => %{"content" => [%{"type" => "text", "text" => text}]}}

  @doc "Pushes an ephemeral event, which subscribers may drop."
  @spec ephemeral(pid(), String.t(), String.t(), map(), keyword()) :: :ok
  def ephemeral(remote, session_id, type, data \\ %{}, opts \\ []),
    do: GenServer.call(remote, {:ephemeral, session_id, type, data, opts})

  @doc "Pushes `n` `llm_delta` frames as fast as the socket takes them."
  @spec flood(pid(), String.t(), pos_integer(), String.t()) :: :ok
  def flood(remote, session_id, n, text \\ "x"),
    do: GenServer.call(remote, {:flood, session_id, n, text}, 120_000)

  @doc "A session's durable log, as the server has it."
  @spec log(pid(), String.t()) :: [map()]
  def log(remote, session_id), do: GenServer.call(remote, {:log, session_id})

  @doc "Every RPC the client has made, oldest first, as `{method, params}`."
  @spec calls(pid()) :: [{String.t(), map()}]
  def calls(remote), do: GenServer.call(remote, :calls)

  @doc """
  The private sessions a daemon registered (`session.register`), by id, as the plane
  keeps their rows. Only a call carrying a plane token `/auth/exchange` minted gets here.
  """
  @spec registered(pid()) :: %{String.t() => map()}
  def registered(remote), do: GenServer.call(remote, :registered)

  @doc """
  Change a registered private session's row as the plane would: `%{"device" => ...,
  "epoch" => ...}` as another device carrying it on, `%{"state" => "erasure_pending"}` as
  an erasure whose key is not destroyed yet.
  """
  @spec hold(pid(), String.t(), map()) :: map()
  def hold(remote, session_id, attrs), do: GenServer.call(remote, {:hold, session_id, attrs})

  @doc "Every plane token `/auth/exchange` has minted."
  @spec plane_tokens(pid()) :: MapSet.t()
  def plane_tokens(remote), do: GenServer.call(remote, :plane_tokens)

  @doc "The refresh tokens the token endpoint was shown, newest first."
  @spec refresh_grants(pid()) :: [String.t()]
  def refresh_grants(remote), do: GenServer.call(remote, :refresh_grants)

  @doc "Drops every worker connection, as a network partition or a worker restart would."
  @spec kill_workers(pid()) :: :ok
  def kill_workers(remote), do: GenServer.call(remote, :kill_workers)

  @doc "Brings the plane up or down; workers are unaffected either way."
  @spec plane(pid(), :up | :down) :: :ok
  def plane(remote, updown), do: GenServer.call(remote, {:plane, updown})

  @doc "Makes the token endpoint refuse the next refresh, so a failed re-login can be tested."
  @spec break_refresh(pid(), boolean()) :: :ok
  def break_refresh(remote, broken? \\ true), do: GenServer.call(remote, {:break_refresh, broken?})

  @doc """
  Fails the next call to `method` with `code`: `:times` calls in a row (default 1), with
  `:data` as the error's `data` (default the call's params).
  """
  @spec fail_next(pid(), String.t(), integer(), String.t(), keyword()) :: :ok
  def fail_next(remote, method, code, message \\ "injected", opts \\ []),
    do: GenServer.call(remote, {:fail_next, method, code, message, opts})

  @doc """
  Holds every answer to `method` from now on, as a plane slow to answer would: the call is
  recorded in `calls/1` and dispatched, and its answer waits until `release/1`. What a
  client's status says while a call is out is read in between.
  """
  @spec stall(pid(), String.t()) :: :ok
  def stall(remote, method), do: GenServer.call(remote, {:stall, method})

  @doc "Lets every held answer go, and holds nothing more."
  @spec release(pid()) :: :ok
  def release(remote), do: GenServer.call(remote, :release)

  @doc "Tells subscribers of a session that their subscription is gone."
  @spec resync(pid(), String.t()) :: :ok
  def resync(remote, session_id), do: GenServer.call(remote, {:resync, session_id})

  @doc "Sends `auth.expiring` on every open worker connection for a session."
  @spec expire_auth(pid(), String.t()) :: :ok
  def expire_auth(remote, session_id), do: GenServer.call(remote, {:expire_auth, session_id})

  @doc "The scopes the handshake reports. `[\"observe\"]` is a viewer token."
  @spec scopes(pid(), [String.t()]) :: :ok
  def scopes(remote, scopes), do: GenServer.call(remote, {:scopes, scopes})

  @doc "Gives the plane a version policy from now on (Decision 868), or takes it away with `nil`."
  def client_versions(remote, versions), do: GenServer.call(remote, {:client_versions, versions})

  @doc """
  Signs from now on with a key of the plane's own, a new one each time, served at
  `/.well-known/troupe-signing-key` (#657). Answers its fingerprint.
  """
  @spec sign(pid()) :: String.t()
  def sign(remote), do: GenServer.call(remote, :sign)

  @doc """
  Refuse a version from now on without signing the refusal, though the plane signs: what a
  refusal the pinned key did not sign looks like to a client (#657).
  """
  @spec unsigned_refusals(pid()) :: :ok
  def unsigned_refusals(remote), do: GenServer.call(remote, :unsigned_refusals)

  @doc "Where the plane says releases are, in its version policy (#657)."
  @spec release_url(pid(), String.t() | nil) :: :ok
  def release_url(remote, url), do: GenServer.call(remote, {:release_url, url})

  @doc """
  Laptops' sessions offered to the person for steering (root #58): the rows `remote.list`
  answers, and `open`, a function of a session id answering `{endpoint, token}`, for
  `remote.open`. A row whose `state` is `offline` is `unavailable` to open.
  """
  @spec offer(pid(), [map()], (String.t() -> {String.t(), String.t()})) :: :ok
  def offer(remote, rows, open), do: GenServer.call(remote, {:offer, rows, open})

  @doc "Sets a session's state (`active`, `dormant`, `read_only`, `erased`)."
  @spec state(pid(), String.t(), String.t()) :: :ok
  def state(remote, session_id, state), do: GenServer.call(remote, {:state, session_id, state})

  @doc "Give a session that waits for a place its place, as the plane's scaler does."
  def place(remote, session_id), do: GenServer.call(remote, {:place, session_id})

  @doc "Say how full a profile is from now on: `capacity` as `%{free, total}`, `max_sessions`."
  def room(remote, name, capacity, max_sessions \\ nil),
    do: GenServer.call(remote, {:room, name, capacity, max_sessions})

  @doc "How many worker connections are open right now."
  @spec worker_connections(pid()) :: non_neg_integer()
  def worker_connections(remote), do: GenServer.call(remote, :worker_connections)

  @doc """
  Moves a session to `worker`, as a drain, a lost pod or an activation elsewhere does:
  the plane names `worker` from now on, and every other worker answers `not_found` for
  the session, as a pod does for one it does not hold.

    * `:drop` (default `true`) closes the old workers' connections to the session;
    * `:gone` lists workers that refuse connections from now on, as a removed pod does;
    * `:held_by` is the worker that really has the session when it is not the one the
      plane names, `nil` for none;
    * `:state` is the session's state on the plane afterwards.
  """
  @spec move(pid(), String.t(), String.t(), keyword()) :: :ok
  def move(remote, session_id, worker, opts \\ []),
    do: GenServer.call(remote, {:move, session_id, worker, opts})

  @doc "A worker `move/4` took away takes connections again."
  @spec revive(pid(), String.t()) :: :ok
  def revive(remote, worker), do: GenServer.call(remote, {:revive, worker})

  @doc "The worker each open worker connection is to, one entry per connection."
  @spec worker_paths(pid()) :: [String.t()]
  def worker_paths(remote), do: GenServer.call(remote, :worker_paths)

  @doc """
  The tools a client has registered with `tools.register`, on the connections still open,
  as the client named them (no `client.` prefix), sorted.
  """
  @spec registered_tools(pid()) :: [String.t()]
  def registered_tools(remote), do: GenServer.call(remote, :registered_tools)

  @doc """
  Sends a server-to-client `tool.invoke` for `name` over the connection that registered it,
  as a pod's agent calling the tool does, and answers the client's reply as it came: a map
  with `"result"` or `"error"`. `{:error, :not_registered}` when no connection offers it.
  """
  @spec invoke_tool(pid(), String.t(), map(), String.t()) :: map() | {:error, :not_registered}
  def invoke_tool(remote, name, arguments, call_id \\ "call-1"),
    do: GenServer.call(remote, {:invoke_tool, name, arguments, call_id}, 30_000)

  @doc "A session as the fixtures describe it, with sensible defaults."
  @spec session(keyword()) :: session()
  def session(fields) do
    id = Keyword.get(fields, :id, "s-" <> Base.encode16(:crypto.strong_rand_bytes(3), case: :lower))

    %{
      id: id,
      title: Keyword.get(fields, :title, "a remote session"),
      owner: Keyword.get(fields, :owner, "alice"),
      team: Keyword.get(fields, :team, "core"),
      profile: Keyword.get(fields, :profile, "code"),
      state: Keyword.get(fields, :state, "active"),
      status: Keyword.get(fields, :status, "idle"),
      tokens: Keyword.get(fields, :tokens, 1234),
      cost: Keyword.get(fields, :cost, 0.42),
      updated_at: Keyword.get(fields, :updated_at, 1_700_000_000_000),
      worker: Keyword.get(fields, :worker, "w1"),
      events: Keyword.get(fields, :events, []),
      kind: Keyword.get(fields, :kind, "team"),
      device: Keyword.get(fields, :device),
      archived: Keyword.get(fields, :archived, false),
      visibility: Keyword.get(fields, :visibility, "private"),
      # How long it lasts (root #1209): a seeded one is normal.
      lifespan: Keyword.get(fields, :lifespan, "normal"),
      # Since when, and by what, it is sensitive (root #1239), `%{"at", "by", "how"}`, nil
      # while it is not; and what its profile says of sharing it, `allow` unless a test says.
      sensitive: Keyword.get(fields, :sensitive),
      sharing: Keyword.get(fields, :sharing, "allow"),
      # The bundle version it is pinned to and its channel's current one (root #1177); a
      # session whose agent is working (`busy`) has a raise kept rather than taken.
      bundle_version: Keyword.get(fields, :bundle_version, 3),
      bundle_current: Keyword.get(fields, :bundle_current, 3),
      busy: Keyword.get(fields, :busy, false),
      # The GitHub repositories it holds, each `owner/name` (root #1207), the first at the
      # workspace's root; `pushing` names one with a push going, which is busy to take off;
      # `max_repositories` the profile's cap.
      repositories: Keyword.get(fields, :repositories, []),
      pushing: Keyword.get(fields, :pushing),
      max_repositories: Keyword.get(fields, :max_repositories, 3),
      # A read-only session parked because its pod would not run it as its agent: the agent it
      # ran as (`agent`) and why it is parked (`failed_reason`, `"agent_not_here"`).
      agent: Keyword.get(fields, :agent),
      failed_reason: Keyword.get(fields, :failed_reason),
      # Why its pods could not wake it (root #1459), as the plane keeps it on the row:
      # `%{"class", "message", "attempts", "last_at", "next_at"}`, nil for one that woke.
      activation_error: Keyword.get(fields, :activation_error)
    }
  end

  ## Server

  @impl true
  def init(opts) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true, backlog: 64])

    {:ok, port} = :inet.port(listen)

    sessions =
      opts
      |> Keyword.get(:sessions, [])
      |> Enum.map(&{&1.id, normalise(&1)})
      |> Map.new()

    state = %{
      listen: listen,
      port: port,
      acceptor: nil,
      sessions: sessions,
      teams: Keyword.get(opts, :teams, [%{"id" => "core", "name" => "Core"}]),
      profiles:
        Keyword.get(opts, :profiles, [
          %{
            "name" => "code",
            "description" => "writes code",
            "health" => "ok",
            "capacity" => %{"free" => 3, "total" => 4}
          }
        ]),
      principal: Keyword.get(opts, :principal, %{"sub" => "alice", "name" => "Alice"}),
      scopes: Keyword.get(opts, :scopes, ["observe", "control"]),
      plane_up?: true,
      connections: %{},
      subscriptions: %{},
      calls: [],
      failures: %{},
      transport: Keyword.get(opts, :transport, :websocket),
      # The version policy, per component, of a plane that has one (Decision 868): its
      # `/rpc` then answers `initialize` and `me.client_versions` as such a plane does.
      # Unset, `/rpc` has neither, as a plane from before it.
      client_versions: Keyword.get(opts, :client_versions),
      # What `me.notifications` answers the person (#1347); unset, the plane is from before it.
      notifications: Keyword.get(opts, :notifications),
      # What `me.connections.list` answers the person; unset, the plane is from before it.
      person_connections: Keyword.get(opts, :person_connections),
      # The plane's own signing key, once `sign/1` gives it one, and where its releases are.
      signing: nil,
      unsigned_refusals: false,
      release_url: nil,
      # The methods `stall/2` holds the answers of, and the connection handlers holding one.
      stalled: MapSet.new(),
      held: [],
      exchange?: Keyword.get(opts, :exchange, true),
      plane_tokens: MapSet.new(),
      # Seconds a plane token from `/auth/exchange` is good for.
      plane_token_ttl: Keyword.get(opts, :plane_token_ttl, 900),
      # The private sessions a daemon registered, by id (issue #365).
      private: %{},
      device: %{code: "DEV-CODE", user_code: "WXYZ-1234", approved?: false},
      refresh_broken?: false,
      # The refresh tokens presented to the token endpoint, newest first.
      refresh_grants: [],
      seq: Map.new(sessions, fn {id, session} -> {id, highest(session.events)} end),
      # The worker that really has a session, where `move/4` said it is not the one the
      # plane names; and the workers that refuse connections.
      holders: %{},
      gone: MapSet.new(),
      # Client-hosted tools (PROTOCOL.md section 8): the challenges issued and not yet
      # spent, what each connection registered, and the `tool.invoke`s waiting on a reply.
      challenges: MapSet.new(),
      client_tools: %{},
      invokes: %{},
      next_invoke: 1,
      # A person's own things (root #62, #55): the artifacts they may see with the text of a
      # Markdown one, the organisation's and their teams' memory documents and their own
      # document's versions, newest first, and the invitations to them.
      artifacts: Keyword.get(opts, :artifacts, []),
      # The triggers `trigger.own.*` answers about (root #1235), `"mine"` marking the caller's
      # own; unset, a plane from before them, which has no such method.
      own_triggers: Keyword.get(opts, :own_triggers),
      own_trigger_refusal: Keyword.get(opts, :own_trigger_refusal),
      # Whether the plane's administrator has artifacts on, as `artifact.list` says it.
      artifacts_enabled: Keyword.get(opts, :artifacts_enabled, true),
      artifact_texts: Keyword.get(opts, :artifact_texts, %{}),
      # The scratchpad documents a sleep lost (`scratch.list` marks them `lost`, `fs.read`
      # of them answers not_found), by name.
      scratch_lost: Keyword.get(opts, :scratch_lost, []),
      memory: Keyword.get(opts, :memory, []),
      own_versions: Keyword.get(opts, :own_versions, []),
      # What `me.memory` says of the person's roles (nil: nothing, as a plane from before
      # them), what the plane decides `admin.memory.*` by where that differs (a role taken
      # away since), and the audit rows its saves wrote.
      memory_roles: Keyword.get(opts, :memory_roles),
      plane_roles: Keyword.get(opts, :plane_roles),
      memory_audit: [],
      invites: Keyword.get(opts, :invites, []),
      # What a pod says it can do at `initialize`, beyond its own: a laptop's relay says
      # `relayed`, and `relayed_allow_session` where it takes an answer for the session.
      capabilities: Keyword.get(opts, :capabilities, %{}),
      # The most `session.events` gives in one page, below what the client asks for, so a
      # test can page a short log in several steps.
      events_page: Keyword.get(opts, :events_page, 500)
    }

    owner = self()
    acceptor = spawn_link(fn -> accept_loop(listen, owner) end)
    {:ok, %{state | acceptor: acceptor}}
  end

  @impl true
  def handle_call(:url, _from, state), do: {:reply, "http://127.0.0.1:#{state.port}", state}
  def handle_call(:user_code, _from, state), do: {:reply, state.device.user_code, state}

  def handle_call({:save_own, text}, _from, state) do
    n = own_document(state)["version"] + 1

    saved = %{
      "version" => n,
      "text" => text,
      "bytes" => byte_size(text),
      "changed_by" => "alice",
      "changed_at" => "2026-10-26T11:00:00Z"
    }

    {:reply, :ok, %{state | own_versions: [saved | state.own_versions]}}
  end

  def handle_call(:approve_device, _from, state),
    do: {:reply, :ok, put_in(state.device.approved?, true)}

  def handle_call({:emit, session_id, type, data, opts}, _from, state) do
    {event, state} = append(state, session_id, type, data, opts)
    push(state, session_id, notification(session_id, event))
    {:reply, event, state}
  end

  def handle_call({:ephemeral, session_id, type, data, opts}, _from, state) do
    event = %{
      "ephemeral" => true,
      "agent" => Keyword.get(opts, :agent, agent_of(state, session_id)),
      "type" => type,
      "data" => data
    }

    push(state, session_id, notification(session_id, event))
    {:reply, :ok, state}
  end

  def handle_call({:flood, session_id, n, text}, _from, state) do
    agent = agent_of(state, session_id)

    for _ <- 1..n do
      event = %{
        "ephemeral" => true,
        "agent" => agent,
        "type" => "llm_delta",
        "data" => %{"kind" => "text", "text" => text}
      }

      push(state, session_id, notification(session_id, event))
    end

    {:reply, :ok, state}
  end

  def handle_call({:log, session_id}, _from, state) do
    {:reply, get_in(state.sessions, [session_id, :events]) || [], state}
  end

  def handle_call(:calls, _from, state), do: {:reply, Enum.reverse(state.calls), state}
  def handle_call(:memory_audit, _from, state), do: {:reply, state.memory_audit, state}
  def handle_call(:memory, _from, state), do: {:reply, state.memory, state}

  def handle_call({:save_level, scope, name, text}, _from, state) do
    memory =
      Enum.map(state.memory, fn doc ->
        if doc["scope"] == scope and doc["name"] == name,
          do: %{doc | "version" => doc["version"] + 1, "text" => text},
          else: doc
      end)

    {:reply, :ok, %{state | memory: memory}}
  end

  def handle_call({:offer, rows, open}, _from, state),
    do: {:reply, :ok, state |> Map.put(:offered, rows) |> Map.put(:opener, open)}

  def handle_call(:registered, _from, state), do: {:reply, state.private, state}

  def handle_call({:place, session_id}, _from, state),
    do: {:reply, :ok, put_in(state.sessions[session_id][:state], "active")}

  def handle_call({:room, name, capacity, max_sessions}, _from, state) do
    profiles =
      Enum.map(state.profiles, fn
        %{"name" => ^name} = p ->
          Map.merge(p, %{"capacity" => capacity, "max_sessions" => max_sessions})

        p ->
          p
      end)

    {:reply, :ok, %{state | profiles: profiles}}
  end

  def handle_call({:hold, session_id, attrs}, _from, state) do
    row = Map.merge(Map.fetch!(state.private, session_id), attrs)
    {:reply, row, %{state | private: Map.put(state.private, session_id, row)}}
  end

  def handle_call(:plane_tokens, _from, state), do: {:reply, state.plane_tokens, state}
  def handle_call(:refresh_grants, _from, state), do: {:reply, state.refresh_grants, state}

  def handle_call(:kill_workers, _from, state) do
    for {pid, %{kind: :worker}} <- state.connections, do: send(pid, :die)
    {:reply, :ok, state}
  end

  def handle_call({:plane, :down}, _from, state) do
    for {pid, %{kind: :plane}} <- state.connections, do: send(pid, :die)
    {:reply, :ok, %{state | plane_up?: false}}
  end

  def handle_call({:plane, :up}, _from, state), do: {:reply, :ok, %{state | plane_up?: true}}

  def handle_call({:break_refresh, broken?}, _from, state),
    do: {:reply, :ok, %{state | refresh_broken?: broken?}}

  def handle_call({:fail_next, method, code, message, opts}, _from, state) do
    failure = {code, message, Keyword.get(opts, :data), Keyword.get(opts, :times, 1)}
    {:reply, :ok, %{state | failures: Map.put(state.failures, method, failure)}}
  end

  def handle_call({:resync, session_id}, _from, state) do
    push(state, session_id, %{
      "jsonrpc" => "2.0",
      "method" => "resync_required",
      "params" => %{"topic" => "session:" <> session_id}
    })

    {:reply, :ok, drop_subscriptions(state, session_id)}
  end

  def handle_call({:expire_auth, session_id}, _from, state) do
    push(state, session_id, %{
      "jsonrpc" => "2.0",
      "method" => "auth.expiring",
      "params" => %{"exp" => System.system_time(:second) + 30}
    })

    {:reply, :ok, state}
  end

  def handle_call({:scopes, scopes}, _from, state), do: {:reply, :ok, %{state | scopes: scopes}}

  def handle_call({:client_versions, versions}, _from, state),
    do: {:reply, :ok, %{state | client_versions: versions}}

  def handle_call(:sign, _from, state) do
    {public, secret} = :crypto.generate_key(:eddsa, :ed25519)

    {:reply, Troupe.Protocol.PlaneSignature.fingerprint(public),
     %{state | signing: %{public: public, secret: secret}}}
  end

  def handle_call({:release_url, url}, _from, state), do: {:reply, :ok, %{state | release_url: url}}

  def handle_call(:unsigned_refusals, _from, state),
    do: {:reply, :ok, %{state | unsigned_refusals: true}}

  def handle_call({:stall, method}, _from, state),
    do: {:reply, :ok, %{state | stalled: MapSet.put(state.stalled, method)}}

  def handle_call(:release, _from, state) do
    for pid <- state.held, do: send(pid, :go)
    {:reply, :ok, %{state | stalled: MapSet.new(), held: []}}
  end

  def handle_call({:state, session_id, session_state}, _from, state),
    do: {:reply, :ok, put_in(state.sessions[session_id][:state], session_state)}

  def handle_call(:worker_connections, _from, state) do
    {:reply, Enum.count(state.connections, fn {_pid, c} -> c.kind == :worker end), state}
  end

  def handle_call({:move, session_id, worker, opts}, _from, state) do
    state =
      state
      |> put_in([:sessions, session_id, :worker], worker)
      |> put_in([:holders, session_id], Keyword.get(opts, :held_by, worker))
      |> Map.update!(:gone, &MapSet.union(&1, MapSet.new(Keyword.get(opts, :gone, []))))

    state =
      case Keyword.fetch(opts, :state) do
        {:ok, session_state} -> put_in(state.sessions[session_id][:state], session_state)
        :error -> state
      end

    if Keyword.get(opts, :drop, true) do
      for {pid, %{kind: :worker, path: path}} <- state.connections,
          Map.get(state.subscriptions, pid) == session_id,
          worker_name(path) != worker,
          do: send(pid, :die)
    end

    {:reply, :ok, state}
  end

  def handle_call({:revive, worker}, _from, state),
    do: {:reply, :ok, %{state | gone: MapSet.delete(state.gone, worker)}}

  def handle_call(:worker_paths, _from, state) do
    paths = for {_pid, %{kind: :worker, path: path}} <- state.connections, do: worker_name(path)
    {:reply, paths, state}
  end

  # One connection handler asking for an answer. Handlers are dumb on purpose:
  # every decision about the protocol is made here, in one place.
  def handle_call({:rpc, kind, method, params, pid}, _from, state) do
    state = %{state | calls: [{method, params} | state.calls]}

    case Map.pop(state.failures, method) do
      {{code, message, data, times}, failures} ->
        failures =
          if times > 1,
            do: Map.put(failures, method, {code, message, data, times - 1}),
            else: failures

        reply = if data, do: {:error, code, message, data}, else: {:error, code, message}
        stalled(%{state | failures: failures}, method, reply, pid)

      {nil, _failures} ->
        {reply, state} =
          cond do
            refused?(kind, method, params) ->
              {{:error, -32_602, "invalid_params"}, state}

            sid = held_elsewhere(state, kind, method, params, pid) ->
              {{:error, -32_005, "not_found", %{"kind" => "session", "id" => sid}}, state}

            true ->
              dispatch(state, kind, method, params, pid)
          end

        stalled(state, method, reply, pid)
    end
  end

  def handle_call({:connected, kind, path, pid}, _from, state) do
    Process.monitor(pid)

    cond do
      kind == :plane and not state.plane_up? ->
        {:reply, :refused, state}

      kind == :worker and MapSet.member?(state.gone, worker_name(path)) ->
        {:reply, :refused, state}

      true ->
        {:reply, :ok, put_in(state.connections[pid], %{kind: kind, path: path})}
    end
  end

  def handle_call(:plane_up?, _from, state), do: {:reply, state.plane_up?, state}

  def handle_call(:registered_tools, _from, state),
    do: {:reply, state.client_tools |> Map.values() |> List.flatten() |> Enum.sort(), state}

  def handle_call({:invoke_tool, name, arguments, call_id}, from, state) do
    case Enum.find(state.client_tools, fn {_pid, names} -> name in names end) do
      nil ->
        {:reply, {:error, :not_registered}, state}

      {pid, _names} ->
        id = "srv-#{state.next_invoke}"

        send(
          pid,
          {:push,
           %{
             "jsonrpc" => "2.0",
             "id" => id,
             "method" => "tool.invoke",
             "params" => %{
               "call_id" => call_id,
               "name" => "client." <> name,
               "arguments" => arguments
             }
           }}
        )

        {:noreply,
         %{state | next_invoke: state.next_invoke + 1, invokes: Map.put(state.invokes, id, from)}}
    end
  end

  def handle_call({:http, method, path, headers, body}, {pid, _tag}, state) do
    {:reply, answer, state} = http(state, method, path, headers, body)
    stalled(state, rpc_method(path, body), answer, pid)
  end

  # The method a `POST /rpc` calls, for `stall/2`; nil for anything else.
  defp rpc_method("/rpc", body) do
    case Jason.decode(body) do
      {:ok, %{"method" => method}} -> method
      _other -> nil
    end
  end

  defp rpc_method(_path, _body), do: nil

  # The client's answer to a `tool.invoke` this server sent.
  @impl true
  def handle_cast({:answered, id, reply}, state) do
    case Map.pop(state.invokes, id) do
      {nil, _invokes} ->
        {:noreply, state}

      {from, invokes} ->
        GenServer.reply(from, Map.take(reply, ["result", "error"]))
        {:noreply, %{state | invokes: invokes}}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {:noreply,
     %{
       state
       | connections: Map.delete(state.connections, pid),
         subscriptions: Map.delete(state.subscriptions, pid),
         client_tools: Map.delete(state.client_tools, pid)
     }}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = :gen_tcp.close(state.listen)
    :ok
  end

  ## The protocol

  # Every method whose schema requires `session_id` on the worker (`Troupe.Protocol.Schema`).
  @addressed ~w(approval.respond blob.get fs.list fs.read fs.upload input.send presence.set
                profile.switch session.archive session.erase session.get session.pin
                session.unpin todo.edit tools.register tools.unregister turn.cancel
                shell.run shell.cancel session.compact session.events
                session.effort.get session.effort.set)

  # What `Troupe.Gateway.Dispatch` refuses a command without, beyond `session_id`, for the
  # commands this client sends. Accepting any spelling is how `profile.switch`,
  # `todo.edit` and `fs.upload` went out with names the worker does not know (issue #99).
  @required %{
    "profile.switch" => ~w(profile),
    "todo.edit" => ~w(action),
    "fs.read" => ~w(path),
    "fs.upload" => ~w(path content),
    "blob.get" => ~w(blob)
  }

  # An artifact in place of bytes names no path and no content.
  defp refused?(:worker, "fs.upload", %{"artifact" => artifact}) when is_binary(artifact),
    do: false

  # `bytes`, base64 of a file that is not text, in place of `content`: one of the two, as
  # the dispatch takes them.
  defp refused?(:worker, "fs.upload", %{"bytes" => bytes} = params) when is_binary(bytes),
    do: not is_binary(params["path"]) or is_binary(params["content"])

  defp refused?(:worker, method, params) when is_map_key(@required, method),
    do: not (Enum.all?(@required[method], &is_binary(params[&1])) and edit?(method, params))

  # A refresh carries its token where `initialize` does, under `auth`.
  defp refused?(:worker, "auth.refresh", params), do: not is_binary(params["auth"]["token"])
  defp refused?(_kind, _method, _params), do: false

  # `add` carries the item's text; `cancel` and `complete` name an item.
  defp edit?("todo.edit", %{"action" => "add"} = params), do: is_binary(params["content"])

  defp edit?("todo.edit", %{"action" => action} = params) when action in ["cancel", "complete"],
    do: is_binary(params["id"])

  defp edit?("todo.edit", _params), do: false
  defp edit?(_method, _params), do: true

  defp dispatch(state, :worker, method, params, _pid)
       when method in @addressed and not is_map_key(params, "session_id") do
    {{:error, -32_602, "invalid_params"}, state}
  end

  # A plane with a version policy (Decision 868): its `initialize` over `/rpc` is `me` and
  # what the policy makes of the client's version, or `update_required`, judged the way
  # the plane judges it.
  defp dispatch(
         %{transport: :http, client_versions: %{} = versions} = state,
         _kind,
         "initialize",
         params,
         pid
       ) do
    info = params["client_info"] || %{}
    component = ClientUpdate.component(info["name"])
    policy = versions[component] || %{}
    {{:ok, me}, state} = dispatch(state, :plane, "me", %{}, pid)

    case component && ClientUpdate.judge(policy, info["version"]) do
      # Signed as `update_required` where the plane signs, as the plane's is (#657).
      {:refuse, why} ->
        data = ClientUpdate.refusal(component, info["version"], policy, why)

        data =
          if state.unsigned_refusals, do: data, else: signed(state, data, data, "update_required")

        {{:error, -32_016, "update_required", data}, state}

      verdict ->
        update =
          case verdict do
            {:ok, action} -> ClientUpdate.client_update(component, policy, action)
            nil -> nil
          end

        {{:ok,
          %{
            "protocol_version" => "1",
            "server_info" => %{"name" => "troupe-plane", "version" => "1.0.0"},
            "principal" => me,
            "client_update" => update
          }}, state}
    end
  end

  defp dispatch(%{client_versions: %{} = versions} = state, _kind, "me.client_versions", _, _) do
    empty = %{"recommended" => nil, "minimum" => nil, "blocked" => []}
    answer = Map.new(~w(tui daemon desktop), &{&1, Map.merge(empty, versions[&1] || %{})})
    release = %{"url" => state.release_url}

    {{:ok,
      signed(state, answer |> Map.put("release", release), %{
        "versions" => answer,
        "release" => release
      })}, state}
  end

  # The worker compares `protocol_version` as a string, and so does this: an integer
  # `1` is refused the way the live worker refuses it.
  defp dispatch(state, _kind, "initialize", %{"protocol_version" => version}, _pid)
       when version != "1" do
    {{:error, -32_602, "unsupported_version"}, state}
  end

  defp dispatch(state, _kind, "initialize", _params, _pid) do
    {{:ok,
      %{
        "server_info" => %{"name" => "fake-remote", "version" => "1.0.0"},
        "protocol_version" => "1",
        "capabilities" =>
          Map.merge(%{"fs" => true, "something_unknown" => true}, state.capabilities),
        "principal" => state.principal,
        "scopes" => state.scopes
      }}, state}
  end

  # Over POST the answers wear the live plane's shapes: `me` says `subject` and
  # `display_name`, and every list arrives under the method's noun.
  defp dispatch(%{transport: :http} = state, _kind, "me", _params, _pid) do
    me = %{
      "subject" => state.principal["sub"],
      "display_name" => state.principal["name"],
      "email" => nil,
      "kind" => "person",
      "teams" => state.teams,
      "profiles" => Enum.map(granted(state), & &1["name"]),
      "platform_admin" => false
    }

    {{:ok, me}, state}
  end

  defp dispatch(state, _kind, "me", _params, _pid) do
    {{:ok, Map.put(state.principal, "teams", state.teams)}, state}
  end

  defp dispatch(%{transport: :http} = state, _kind, "profiles.list", _params, _pid),
    do: {{:ok, %{"profiles" => Enum.map(granted(state), &live_profile/1)}}, state}

  defp dispatch(state, _kind, "profiles.list", _params, _pid), do: {{:ok, granted(state)}, state}

  # What a profile gives a session of the caller's, composed as the plane composes it from
  # what it enforces; a profile not granted to them, or none of that name, is `not_found`.
  defp dispatch(state, _kind, "profile.get", %{"name" => name} = params, _pid) do
    case Enum.find(granted(state), &(&1["name"] == name)) do
      nil -> {{:error, -32_005, "not_found", %{"profile" => name}}, state}
      profile -> {{:ok, profile_view(profile, state, params["team"])}, state}
    end
  end

  defp dispatch(state, _kind, "sessions.list", params, _pid) do
    sessions =
      state.sessions
      |> Map.values()
      |> Enum.filter(&matches?(&1, params))

    case state.transport do
      :http -> {{:ok, %{"sessions" => Enum.map(sessions, &live_summary/1)}}, state}
      _socket -> {{:ok, Enum.map(sessions, &summary/1)}, state}
    end
  end

  defp dispatch(state, _kind, "session.create", params, _pid) do
    id = "s-" <> Base.encode16(:crypto.strong_rand_bytes(3), case: :lower)
    profile = Enum.find(state.profiles, &(&1["name"] == (params["profile"] || "code")))
    {free, max, running} = room_of(profile, state)
    teams = List.wrap(profile["teams"])

    cond do
      # Whose it is: with more than one of the person's teams on the profile and none named,
      # the plane asks rather than guess whose budget pays.
      params["team"] == nil and length(teams) > 1 ->
        {{:error, -32_602, "invalid_params", %{"reason" => "choose a team", "teams" => teams}},
         state}

      max && running >= max ->
        reason = "#{profile["name"]} allows #{max} session(s) at once, and they are running"

        {{:error, -32_008, "capacity",
          %{"profile" => profile["name"], "max_sessions" => max, "reason" => reason}}, state}

      true ->
        create(state, id, params, free)
    end
  end

  # The plane's fork (root Decision 812): a session of the parent's team and profile, whose
  # stream starts with the parent's events, as a pod that copied them would serve it.
  defp dispatch(state, _kind, "session.fork", params, _pid) do
    case Map.fetch(state.sessions, params["session_id"]) do
      {:ok, parent} ->
        id = "s-" <> Base.encode16(:crypto.strong_rand_bytes(3), case: :lower)
        child = %{parent | id: id, title: "fork of " <> parent.title, state: "active"}
        state = put_in(state.sessions[id], child)

        {{:ok,
          %{
            "session_id" => id,
            "endpoint" => endpoint(state, child.worker),
            "token" => token(id),
            "state" => "active"
          }}, state}

      :error ->
        {{:error, -32_005, "no such session"}, state}
    end
  end

  # The plane's archive: the owner's alone, refused to anybody else as the plane refuses it.
  # A running session is put to sleep first; work in it later does not bring it back.
  defp dispatch(state, :plane, method, %{"session_id" => id}, _pid)
       when method in ["session.archive", "session.unarchive"] do
    archived? = method == "session.archive"
    me = state.principal["sub"]

    case Map.fetch(state.sessions, id) do
      {:ok, %{owner: ^me} = session} ->
        session = %{session | state: if(archived?, do: "dormant", else: session.state)}
        session = Map.put(session, :archived, archived?)
        state = put_in(state.sessions[id], session)
        {{:ok, live_summary(session)}, state}

      {:ok, _theirs} ->
        {{:error, -32_004, "forbidden", %{"required_role" => "owner"}}, state}

      :error ->
        {{:error, -32_005, "no such session"}, state}
    end
  end

  # The plane's move of a session parked because its pod would not run it as its agent: the
  # owner's alone, `conflict` for one not parked so, `invalid_params` naming the agents the
  # profile offers for one it does not; asleep again, as the agent, once moved.
  # Try again on a session its pods could not wake (root #1459): asleep with nothing kept, so
  # the wake after it opens it; one parked read-only is refused.
  defp dispatch(state, :plane, "session.retry", %{"session_id" => id}, _pid) do
    case Map.fetch(state.sessions, id) do
      {:ok, %{state: "read_only"}} ->
        {{:error, -32_006, "conflict",
          %{"reason" => "this session is read-only, and nothing wakes it"}}, state}

      {:ok, session} ->
        session = %{session | state: "dormant", activation_error: nil}
        {{:ok, pod_row(session, state.principal["sub"])}, put_in(state.sessions[id], session)}

      :error ->
        {{:error, -32_005, "no such session"}, state}
    end
  end

  defp dispatch(state, :plane, "session.agent.set", %{"session_id" => id} = params, _pid) do
    me = state.principal["sub"]

    case Map.fetch(state.sessions, id) do
      {:ok, %{owner: ^me, state: "read_only", failed_reason: "agent_not_here"} = session} ->
        offered = offered_agents(state, session.profile)

        if params["agent"] in offered do
          session = %{session | state: "dormant", failed_reason: nil, agent: params["agent"]}
          state = put_in(state.sessions[id], session)
          {{:ok, pod_row(session, me)}, state}
        else
          {{:error, -32_602, "invalid_params",
            %{
              "field" => "agent",
              "agent" => params["agent"],
              "agents" => offered,
              "reason" =>
                "#{params["agent"]} is not an agent #{session.profile} offers; it offers " <>
                  Enum.join(offered, ", ")
            }}, state}
        end

      {:ok, %{owner: ^me}} ->
        {{:error, -32_006, "conflict",
          %{
            "reason" =>
              "this session is not parked for its agent, so there is nothing to move it from"
          }}, state}

      {:ok, _theirs} ->
        {{:error, -32_004, "forbidden", %{"required_role" => "owner"}}, state}

      :error ->
        {{:error, -32_005, "no such session"}, state}
    end
  end

  # The plane's name for a session and its place at the top: the owner's alone, as the
  # plane's archive is; an empty name takes it off.
  defp dispatch(state, :plane, method, %{"session_id" => id} = params, _pid)
       when method in ["session.title.set", "session.pin", "session.unpin"] do
    me = state.principal["sub"]

    case Map.fetch(state.sessions, id) do
      {:ok, %{owner: ^me} = session} ->
        session =
          case method do
            "session.title.set" ->
              %{
                session
                | title:
                    if(String.trim(params["title"] || "") == "",
                      do: nil,
                      else: String.trim(params["title"])
                    )
              }

            pin ->
              Map.put(session, :pinned, pin == "session.pin")
          end

        state = put_in(state.sessions[id], session)
        {{:ok, Map.put(live_summary(session), "pinned", Map.get(session, :pinned, false))}, state}

      {:ok, _theirs} ->
        {{:error, -32_004, "forbidden", %{"required_role" => "owner"}}, state}

      :error ->
        {{:error, -32_005, "no such session"}, state}
    end
  end

  # Given to the team or taken back, the owner's alone (root #1169): the row answered as
  # `session.get` answers it, and the log's line, which the pod writes, pushed to whoever
  # is attached.
  defp dispatch(state, :plane, "session.visibility.set", %{"session_id" => id} = params, _pid) do
    me = state.principal["sub"]
    visibility = params["visibility"]

    case Map.fetch(state.sessions, id) do
      # A sensitive session's profile refuses giving it to the team, or holds it for a team
      # administrator's yes (root #1239).
      {:ok, %{owner: ^me, sensitive: %{}, sharing: sharing} = session}
      when visibility == "team" and sharing in ["ask", "deny"] ->
        sensitive_share(state, session, "visibility", %{"visibility" => "team"})

      {:ok, %{owner: ^me} = session} when visibility in ["team", "private"] ->
        session = Map.put(session, :visibility, params["visibility"])
        state = put_in(state.sessions[id], session)

        {event, state} =
          append(
            state,
            id,
            "session_visibility_changed",
            %{
              "visibility" => params["visibility"],
              "by" => me,
              "by_name" => state.principal["name"]
            },
            []
          )

        push(state, id, notification(id, event))
        {{:ok, pod_row(session, me)}, state}

      {:ok, %{owner: ^me}} ->
        {{:error, -32_602, "invalid_params", %{"reason" => "visibility is team or private"}}, state}

      {:ok, _theirs} ->
        {{:error, -32_004, "forbidden", %{"required_role" => "owner"}}, state}

      :error ->
        {{:error, -32_005, "no such session"}, state}
    end
  end

  # The owner's yes to what the harness proposed (root #1208): what the plane made, and the
  # log's line the pod writes, pushed to whoever is attached.
  defp dispatch(state, :plane, "session.proposal.accept", %{"session_id" => id} = params, _pid) do
    me = state.principal["sub"]

    case Map.fetch(state.sessions, id) do
      {:ok, %{owner: ^me}} ->
        made = %{"team" => "eng", "name" => "rerun-weekly-numbers", "url" => nil}

        {event, state} =
          append(
            state,
            id,
            "proposal_answered",
            %{
              "id" => params["id"],
              "decision" => "accepted",
              "result" => made,
              "by_name" => state.principal["name"]
            },
            []
          )

        push(state, id, notification(id, event))

        ran =
          if params["run_now"],
            do: %{"run" => %{"id" => "run-1", "session_id" => "s-run", "state" => "running"}},
            else: %{}

        {{:ok, made |> Map.put("edited", []) |> Map.merge(ran)}, state}

      {:ok, _theirs} ->
        {{:error, -32_004, "forbidden", %{"required_role" => "owner"}}, state}

      :error ->
        {{:error, -32_005, "no such session"}, state}
    end
  end

  # The owner's no to what the harness proposed: the log's line, pushed to whoever is attached.
  defp dispatch(state, :worker, "session.proposal.answer", %{"session_id" => id} = params, _pid) do
    {event, state} =
      append(
        state,
        id,
        "proposal_answered",
        %{"id" => params["id"], "decision" => params["decision"]},
        []
      )

    push(state, id, notification(id, event))
    {{:ok, %{"accepted" => true}}, state}
  end

  # Marked sensitive by its owner, one-way (root #1239): the row answered as `session.get`
  # answers it, and the log's line, which the pod writes, pushed to whoever is attached. A
  # session sensitive already is answered as it is.
  defp dispatch(state, :plane, "session.sensitive.set", %{"session_id" => id} = params, _pid) do
    me = state.principal["sub"]
    one_way? = params["sensitive"] == true

    case Map.fetch(state.sessions, id) do
      {:ok, %{owner: ^me}} when not one_way? ->
        {{:error, -32_602, "invalid_params", %{"field" => "sensitive"}}, state}

      {:ok, %{owner: ^me, sensitive: %{}} = session} ->
        {{:ok, pod_row(session, me)}, state}

      {:ok, %{owner: ^me} = session} ->
        mark = hand_mark(state)
        session = Map.put(session, :sensitive, mark)
        state = put_in(state.sessions[id], session)
        data = Map.put(mark, "display_name", state.principal["name"])
        {event, state} = append(state, id, "session_marked_sensitive", data, [])
        push(state, id, notification(id, event))
        {{:ok, pod_row(session, me)}, state}

      {:ok, _theirs} ->
        {{:error, -32_004, "forbidden", %{"required_role" => "owner"}}, state}

      :error ->
        {{:error, -32_005, "no such session"}, state}
    end
  end

  # How long it lasts, the owner's alone (root #1209): the row answered as `session.get`
  # answers it, and the log's line, which the pod writes, pushed to whoever is attached.
  defp dispatch(state, :plane, "session.lifespan.set", %{"session_id" => id} = params, _pid) do
    me = state.principal["sub"]
    to = params["lifespan"]

    case Map.fetch(state.sessions, id) do
      {:ok, %{owner: ^me} = session} when to in ["throwaway", "normal", "persistent"] ->
        from = Map.get(session, :lifespan, "normal")
        session = Map.put(session, :lifespan, to)
        state = put_in(state.sessions[id], session)

        {event, state} =
          append(
            state,
            id,
            "session_lifespan_changed",
            %{"from" => from, "to" => to, "actor" => me},
            []
          )

        push(state, id, notification(id, event))
        {{:ok, pod_row(session, me)}, state}

      {:ok, %{owner: ^me}} ->
        {{:error, -32_602, "invalid_params", %{"field" => "lifespan"}}, state}

      {:ok, _theirs} ->
        {{:error, -32_004, "forbidden", %{"required_role" => "owner"}}, state}

      :error ->
        {{:error, -32_005, "no such session"}, state}
    end
  end

  # Raised to its channel's current version, the owner's alone (root #1177): at once with the
  # log's `config_upgraded`, pushed to whoever is attached; kept while its agent works.
  defp dispatch(state, :plane, "session.bundle.raise", %{"session_id" => id}, _pid) do
    me = state.principal["sub"]

    case Map.fetch(state.sessions, id) do
      {:ok, %{owner: ^me, bundle_version: from, bundle_current: to}} when from >= to ->
        {{:ok, pod_row(state.sessions[id], me)}, state}

      {:ok, %{owner: ^me, busy: true, bundle_current: to}} ->
        state = put_in(state.sessions[id][:bundle_raise_to], to)
        reason = "the agent is working; the session moves to v#{to} when it is done"

        {{:error, -32_006, "conflict",
          %{"reason" => reason, "status" => "acting", "raise_to" => to}}, state}

      {:ok, %{owner: ^me, bundle_version: from, bundle_current: to} = session} ->
        state = put_in(state.sessions[id], Map.put(session, :bundle_version, to))

        data = %{
          "channel" => "stable",
          "from" => from,
          "to" => to,
          "hash" => "sha256:#{to}",
          "reason" => "raised",
          "by" => me,
          "by_name" => state.principal["name"]
        }

        {event, state} = append(state, id, "config_upgraded", data, [])
        push(state, id, notification(id, event))
        {{:ok, pod_row(state.sessions[id], me)}, state}

      {:ok, _theirs} ->
        {{:error, -32_004, "forbidden", %{"required_role" => "owner"}}, state}

      :error ->
        {{:error, -32_005, "no such session"}, state}
    end
  end

  # A GitHub repository attached or taken off, the owner's alone (root #1207): within the
  # cap and once each, refused as busy while a push on it is going; the log's
  # `session_repository_changed` pushed to whoever is attached.
  defp dispatch(state, :plane, method, %{"session_id" => id} = params, _pid)
       when method in ["session.repository.add", "session.repository.remove"] do
    me = state.principal["sub"]
    full = repository_name(params["repository"])

    case Map.fetch(state.sessions, id) do
      {:ok, %{owner: ^me} = session} ->
        held = Map.get(session, :repositories, [])
        repositories_change(state, id, session, method, full, held)

      {:ok, _theirs} ->
        {{:error, -32_004, "forbidden", %{"required_role" => "owner"}}, state}

      :error ->
        {{:error, -32_005, "no such session"}, state}
    end
  end

  defp dispatch(state, _kind, "session.open", params, _pid) do
    id = params["session_id"]

    waking? = params["mode"] == "activate"

    case Map.fetch(state.sessions, id) do
      # A wake on a profile with no free place waits for one as a create does, until
      # `place/2`; one already waiting is answered the same.
      {:ok, %{state: asleep, profile: name}} when waking? and asleep in ["dormant", "pending"] ->
        if asleep == "pending" or no_place?(state, name),
          do:
            {{:ok, waiting_for(id, name, state.sessions[id][:activation_error])},
             put_in(state.sessions[id][:state], "pending")},
          else: opened(state, id, params)

      {:ok, _session} ->
        opened(state, id, params)

      :error ->
        {{:error, -32_005, "no such session"}, state}
    end
  end

  defp dispatch(state, _kind, "token.mint", params, _pid) do
    id = params["session_id"]

    case state.sessions[id] do
      %{state: "pending", profile: profile} = session ->
        {{:ok, waiting_for(id, profile, session[:activation_error])}, state}

      %{worker: worker} ->
        {{:ok, %{"session_id" => id, "endpoint" => endpoint(state, worker), "token" => token(id)}},
         state}

      nil ->
        {{:ok, %{"token" => token(id)}}, state}
    end
  end

  defp dispatch(state, _kind, "subscribe", %{"topic" => "fleet"}, pid) do
    {{:ok, %{}}, put_in(state.subscriptions[pid], :fleet)}
  end

  # From the session's latest checkpoint, as the servers start one (root #1181): the answer
  # carries it and the seq its facts stand for, and the replay is everything after that.
  defp dispatch(state, kind, "subscribe", %{"from" => "checkpoint"} = params, pid) do
    "session:" <> id = params["topic"]
    events = state.sessions[id][:events] || []
    checkpoint = events |> Enum.filter(&(&1["type"] == "checkpoint")) |> List.last()
    from_seq = if checkpoint, do: checkpoint["data"]["through"], else: 0
    params = params |> Map.delete("from") |> Map.put("from_seq", from_seq)
    {{:ok, answer}, state} = dispatch(state, kind, "subscribe", params, pid)
    {{:ok, Map.merge(answer, %{"checkpoint" => checkpoint, "from_seq" => from_seq})}, state}
  end

  defp dispatch(state, _kind, "subscribe", %{"topic" => "session:" <> id} = params, pid) do
    from_seq = params["from_seq"] || 0
    events = state.sessions[id][:events] || []

    # The replay lands in the handler's mailbox while it is still blocked on
    # this call, so it goes out after the reply, in order, and never repeats
    # anything the client already has.
    replay = Enum.filter(events, &(&1["seq"] > from_seq))

    for event <- replay, do: send(pid, {:push, notification(id, event)})

    head = events |> Enum.map(& &1["seq"]) |> Enum.max(fn -> 0 end)
    {{:ok, %{"head_seq" => head}}, put_in(state.subscriptions[pid], id)}
  end

  # A page of the history before a seq, oldest first, about `limit` (500 when absent), cut
  # at a turn by the rule the plane's own `session.events` cuts by: it may be shorter than
  # asked, or longer for a turn longer than the page.
  defp dispatch(
         state,
         _kind,
         "session.events",
         %{"session_id" => id, "before" => before} = params,
         _pid
       )
       when is_integer(before) and before >= 1 do
    events = state.sessions[id][:events] || []
    by_seq = Map.new(events, &{&1["seq"], &1})

    read = fn from, below ->
      for e <- events, e["seq"] > from and e["seq"] < below, do: Event.from_json(e)
    end

    {page, more} = History.page(read, before, min(params["limit"] || 500, state.events_page))
    {{:ok, %{"events" => Enum.map(page, &by_seq[&1.seq]), "more" => more}}, state}
  end

  defp dispatch(state, _kind, "unsubscribe", _params, pid),
    do: {{:ok, %{"accepted" => true}}, Map.update!(state, :subscriptions, &Map.delete(&1, pid))}

  defp dispatch(state, _kind, "auth.refresh", _params, _pid),
    do: {{:ok, %{"accepted" => true}}, state}

  # Two steps, as the worker does it: no consent, or one whose challenge is not one this
  # server issued and has not spent, gets a fresh challenge; a spent one registers the
  # tools with this connection, which a drop takes away again.
  defp dispatch(state, :worker, "tools.register", %{"tools" => [_ | _] = tools} = params, pid) do
    names = Enum.map(tools, & &1["name"])
    challenge = get_in(params, ["consent", "challenge"])

    if is_binary(challenge) and MapSet.member?(state.challenges, challenge) do
      state = %{
        state
        | challenges: MapSet.delete(state.challenges, challenge),
          client_tools: Map.put(state.client_tools, pid, names)
      }

      {{:ok,
        %{"registered" => Enum.map(names, &("client." <> &1)), "taint" => "personal_connector"}},
       state}
    else
      fresh = "ch-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
      n = length(names)

      {{:error, -32_013, "consent_required",
        %{
          "challenge" => fresh,
          "prompt" =>
            "Let this session run #{n} #{if n == 1, do: "tool", else: "tools"} on your machine?",
          "tools" => names
        }}, %{state | challenges: MapSet.put(state.challenges, fresh)}}
    end
  end

  # Commands answer `{accepted: true}` and nothing else; the effect is an event.
  defp dispatch(state, _kind, "input.send", params, pid) do
    id = session_of(state, pid)
    command = params["command_id"]

    {queued, state} =
      append(state, id, "input_queued", %{"text" => params["text"]}, command_id: command)

    {accepted, state} = append(state, id, "input_accepted", %{}, command_id: command)
    push(state, id, notification(id, queued))
    push(state, id, notification(id, accepted))

    {{:ok, %{"accepted" => true}}, state}
  end

  # A pod runs the person's command in its working copy (root Decision 813): here as if it
  # printed one line and exited, which is all a client draws from.
  defp dispatch(state, :worker, "shell.run", params, pid) do
    id = session_of(state, pid)
    run_id = "sh-#{length(state.calls)}"

    data = %{
      "run_id" => run_id,
      "command" => params["command"],
      "output" => "ran on the pod\n",
      "ended" => "exited",
      "exit_status" => 0,
      "agent" => params["agent"] != false
    }

    {event, state} = append(state, id, "user_shell", data, command_id: params["command_id"])
    push(state, id, notification(id, event))
    {{:ok, %{"accepted" => true, "run_id" => run_id}}, state}
  end

  defp dispatch(state, :worker, "shell.cancel", params, _pid),
    do: {{:ok, %{"accepted" => true, "run_id" => params["run_id"]}}, state}

  defp dispatch(state, _kind, "fs.list", params, pid) do
    _ = pid

    entries =
      case params["path"] do
        "session:/" <> _ = _path ->
          [
            %{"name" => "README.md", "path" => "README.md", "kind" => "file", "size" => 12},
            %{"name" => "lib", "path" => "lib", "kind" => "directory", "size" => 0}
          ]

        _ ->
          []
      end

    {{:ok, %{"entries" => entries}}, state}
  end

  # A scratchpad document (root Decision 870): Markdown, so a pane that draws it as a
  # reply can be told from one that prints it.
  defp dispatch(state, _kind, "fs.read", %{"path" => "scratch:/" <> name}, _pid) do
    if name in state.scratch_lost do
      {{:error, -32_005, "not_found", %{"reason" => "#{name} was lost while the session slept"}},
       state}
    else
      {{:ok, %{"content" => "# The plan\n\n- **copy** the table\n- switch #{name}\n"}}, state}
    end
  end

  defp dispatch(state, _kind, "scratch.list", _params, _pid) do
    {{:ok, %{"documents" => Enum.map(state.scratch_lost, &%{"name" => &1, "lost" => true})}}, state}
  end

  defp dispatch(state, _kind, "fs.read", _params, _pid),
    do: {{:ok, %{"content" => "hello from the worker\n"}}, state}

  # A pod fetching an artifact into the session's workspace over its control link:
  # the version's text lands as `index.md` under `session:/`.
  defp dispatch(state, _kind, "fs.upload", %{"artifact" => artifact} = params, pid) do
    id = session_of(state, pid)

    case {Enum.find(state.artifacts, &(&1["id"] == artifact)), state.artifact_texts[artifact]} do
      {%{} = row, text} when is_binary(text) ->
        {event, state} =
          append(state, id, "fs_changed", %{"path" => "index.md"}, command_id: params["command_id"])

        push(state, id, notification(id, event))

        {{:ok,
          %{
            "artifact" => artifact,
            "title" => row["title"],
            "version" => params["version"] || row["version"],
            "files" => [%{"path" => "index.md", "bytes" => byte_size(text)}]
          }}, state}

      _none ->
        {{:error, -32_005, "not_found", %{"reason" => "no artifact #{artifact} you can see"}},
         state}
    end
  end

  defp dispatch(state, _kind, "fs.upload", params, pid) do
    id = session_of(state, pid)

    {event, state} =
      append(state, id, "fs_changed", %{"path" => params["path"]}, command_id: params["command_id"])

    push(state, id, notification(id, event))

    # The size answered is the file's: its text, or its base64 decoded.
    size =
      case params do
        %{"bytes" => bytes} -> byte_size(Base.decode64!(bytes))
        %{"content" => content} -> byte_size(content)
      end

    {{:ok, %{"path" => params["path"], "bytes" => size}}, state}
  end

  # A daemon taking a private session over from another device (root Decision 785): one
  # epoch on, under its name, where the epoch it read is still the row's.
  defp dispatch(
         state,
         :plane,
         "session.register",
         %{"session_id" => id, "claim" => true} = params,
         _pid
       ) do
    held = params["epoch"]

    case state.private[id] do
      %{"epoch" => ^held} = row ->
        taken = %{row | "epoch" => held + 1, "device" => params["device"]}
        {{:ok, taken}, %{state | private: Map.put(state.private, id, taken)}}

      nil ->
        {{:error, -32_005, "not_found"}, state}

      _passed ->
        {{:error, -32_007, "stale_version"}, state}
    end
  end

  # A daemon registering a private session it runs (issue #365): a row at epoch 1 the
  # first time, the same row after, as the plane keeps one.
  defp dispatch(state, :plane, "session.register", %{"session_id" => id} = params, _pid) do
    row =
      Map.get(state.private, id, %{
        "session_id" => id,
        "kind" => "private",
        "epoch" => 1,
        "device" => params["device"],
        "last_seq" => 0
      })

    {{:ok, row}, %{state | private: Map.put(state.private, id, row)}}
  end

  # A registered private session's row, as its owner reads it. One nobody registered is
  # left to the fall-through, as before this answered anything.
  defp dispatch(%{private: private} = state, :plane, "session.get", %{"session_id" => id}, _pid)
       when is_map_key(private, id),
       do: {{:ok, private[id]}, state}

  # A pod session's row, with whose it is and the team it runs for.
  defp dispatch(%{sessions: sessions} = state, :plane, "session.get", %{"session_id" => id}, _pid)
       when is_map_key(sessions, id),
       do: {{:ok, pod_row(sessions[id], state.principal["sub"])}, state}

  defp dispatch(state, _kind, "blob.get", params, _pid) do
    bytes = "the whole blob"

    {{:ok,
      %{
        "blob" => params["blob"],
        "size" => byte_size(bytes),
        "encoding" => "base64",
        "data" => Base.encode64(bytes)
      }}, state}
  end

  # A pod's harness lists the command table a daemon does (the worker's
  # `harness_auth_test`), with the bundle's agents beside the built-ins; the palette greys
  # the rows only a session on this machine can run.
  defp dispatch(state, :worker, "commands.list", _params, _pid),
    do: {{:ok, %{"commands" => Troupe.Commands.list([])}}, state}

  # What is in force in the session on its pod, as a worker answers `config.get` naming
  # it (the worker's `config_explain_test`): the profile's settings and rules, the
  # platform's switch, the session's terms and its repository's file, nothing writable.
  defp dispatch(state, :worker, "config.get", %{"session_id" => sid}, _pid) do
    key = fn key, value, layer, source, extra ->
      Map.merge(
        %{
          "key" => key,
          "value" => value,
          "layer" => layer,
          "source" => source,
          "scopes" => [],
          "enforced" => nil
        },
        extra
      )
    end

    machinery = fn name, value, layer, source ->
      if "control" in state.scopes,
        do: key.(name, value, layer, source, %{}),
        else: key.(name, "set by the profile", layer, source, %{"withheld" => true})
    end

    answer = %{
      "session_id" => sid,
      "pod" => true,
      "workspace" => "/state/workspaces/" <> sid,
      "trusted" => false,
      "files" => [
        %{
          "scope" => "project",
          "path" => "/state/workspaces/#{sid}/.troupe/config.yaml",
          "exists" => true
        }
      ],
      "organisation" => [],
      "keys" => [
        key.(
          "models.default",
          "pod-model",
          "profile",
          "the profile fixing (TROUPE_MODEL)",
          %{}
        ),
        key.("max_turns", 7, "session", "the session's terms", %{}),
        # What the session runs on, which a pod shows only to someone who may steer it.
        machinery.(
          "base_url",
          "http://llm.example.test/v1",
          "profile",
          "the profile fixing (TROUPE_BASE_URL)"
        ),
        machinery.("state_dir", "/state", "cli", "the platform"),
        key.("compact_at", 0.6, "project", "/state/workspaces/#{sid}/.troupe/config.yaml", %{}),
        key.("managed_permission_rules_only", true, "enforced", "the plane's platform settings", %{
          "enforced" => %{"value" => true, "source" => "the plane's platform settings"}
        })
      ],
      "permissions" => [
        %{
          "action" => "deny",
          "rule" => "shell(curl)",
          "tool" => "shell",
          "pattern" => "curl",
          "scope" => "profile",
          "source" => "standard",
          "ignored" => nil
        }
      ],
      "warnings" => [],
      "errors" => []
    }

    {{:ok, answer}, state}
  end

  # A pod's agents are its bundle's (root Decision 841): listed and read whole as a
  # worker's harness answers them, and never written there.
  defp dispatch(state, :worker, "agents.list", _params, _pid),
    do: {{:ok, %{"agents" => [pod_agent()], "skipped" => []}}, state}

  defp dispatch(state, :worker, "agents.get", %{"name" => "build"}, _pid) do
    {{:ok,
      Map.merge(pod_agent(), %{
        "mode" => "primary",
        "tools" => "all",
        "permissions" => %{},
        "prompt" => "You build what the team asks for.",
        "path" => "/bundle/agents/build.md",
        "text" => "---\nmode: primary\n---\nYou build what the team asks for.\n",
        "editable" => false,
        "editable_reason" =>
          "On the platform the agents come from the profile's bundle and are read-only here.",
        "also" => [],
        "running" => []
      })}, state}
  end

  defp dispatch(state, _kind, method, _params, _pid)
       when method in [
              "turn.cancel",
              "approval.respond",
              "todo.edit",
              "profile.switch",
              "session.compact"
            ],
       do: {{:ok, %{"accepted" => true}}, state}

  defp dispatch(state, _kind, "session.effort.get", _params, _pid) do
    view = %{
      "model" => "claude-opus-5-6",
      "effort" => %{
        "chosen" => nil,
        "value" => "medium",
        "source" => nil,
        "takes" => true,
        "limit" => "medium",
        "limit_source" => "organisation",
        "choices" => ["low", "medium"]
      },
      "temperature" => %{
        "chosen" => nil,
        "value" => nil,
        "takes" => false,
        "why" => "claude-opus-5-6 takes no temperature."
      }
    }

    {{:ok, view}, state}
  end

  defp dispatch(state, _kind, "session.effort.set", _params, _pid),
    do: {{:ok, %{"accepted" => true}}, state}

  # Laptops' sessions offered for steering (root #58), as `offer/3` set them.
  defp dispatch(state, _kind, "remote.list", _params, _pid),
    do: {{:ok, %{"sessions" => Map.get(state, :offered, [])}}, state}

  defp dispatch(state, _kind, "remote.open", params, _pid) do
    sid = params["session_id"]

    case Enum.find(Map.get(state, :offered, []), &(&1["id"] == sid)) do
      nil ->
        {{:error, -32_005, "not_found", %{"kind" => "session", "id" => sid}}, state}

      %{"state" => "offline"} = row ->
        {{:error, -32_010, "unavailable", %{"offline_since" => row["offline_since"]}}, state}

      _row ->
        {endpoint, token} = state.opener.(sid)

        {{:ok,
          %{
            "session_id" => sid,
            "kind" => "remote",
            "state" => "active",
            "endpoint" => endpoint,
            "role" => "collaborator",
            "token" => token,
            "expires_at" => System.system_time(:second) + 900
          }}, state}
    end
  end

  # A person's artifacts, as the plane answers them for the person signed in.
  defp dispatch(state, _kind, "artifact.list", params, _pid) do
    rows =
      if params["shared"] == true,
        do: Enum.filter(state.artifacts, &(&1["scope"] == "shared")),
        else: state.artifacts

    # Every row says whose it is and whether this person may hand it on, as the plane does:
    # one the test gave no word on is the person's own, theirs to transfer.
    rows =
      Enum.map(rows, fn row ->
        row
        |> Map.put_new("owner_team", nil)
        |> Map.put_new("may_transfer", row["mine"] == true)
      end)

    {{:ok,
      %{
        "enabled" => state.artifacts_enabled,
        "profiles" => [],
        "teams" => Enum.map(state.teams, & &1["name"]),
        "organisation" => "Example",
        "artifacts" => rows
      }}, state}
  end

  # A new version says nothing of whose the artifact is: that is `artifact.transfer`'s.
  defp dispatch(state, _kind, "artifact.publish", %{"id" => id, "owner" => owner}, _pid)
       when is_binary(id) and not is_nil(owner) do
    {{:error, -32_602, "invalid_params",
      %{
        "reason" =>
          "whose an artifact is does not change with a version; artifact.transfer moves it"
      }}, state}
  end

  # The single team a visibility named before the set is refused, naming the set's method.
  defp dispatch(state, _kind, "artifact.publish", %{"visibility" => visibility}, _pid)
       when visibility not in [nil, "private", "organisation"] do
    {{:error, -32_602, "invalid_params",
      %{
        "reason" =>
          "visibility is private or organisation, not #{inspect(visibility)}; " <>
            "the teams that read it are teams, and artifact.access.set changes them"
      }}, state}
  end

  # A publication is the person's whatever teams read it, or the one team's in `teams`
  # where `owner` says `team`, and then every member of the team owns it.
  defp dispatch(state, _kind, "artifact.publish", params, _pid) do
    id = "art-new#{length(state.artifacts)}"
    teams = List.wrap(params["teams"])
    visibility = params["visibility"] || "private"

    owner_team =
      case {teams, params["owner"]} do
        {[team], "team"} -> team
        _ -> nil
      end

    row = %{
      "id" => id,
      "title" => params["title"],
      "kind" => params["kind"],
      "visibility" => visibility,
      "teams" => teams,
      "scope" => if(visibility == "private" and teams == [], do: "private", else: "mine"),
      "version" => 1,
      "mine" => true,
      "role" => "owner",
      "owner_team" => owner_team,
      "may_transfer" => true,
      "blocked_count" => 0
    }

    # What the artifacts host blocks in it, which the plane reads from the files: none here.
    {{:ok, Map.merge(row, %{"url" => "http://127.0.0.1:#{state.port}/a/#{id}/", "blocked" => []})},
     %{state | artifacts: [row | state.artifacts]}}
  end

  # Whose an artifact is, moved, answered as `artifact.get` answers it: the person's own
  # to a team they are in; a team's back to them where they administer the team (the
  # row's `may_transfer`, as the plane says it of a member) or administer the platform.
  # The refusals are the plane's sentences.
  defp dispatch(state, _kind, "artifact.transfer", %{"id" => id, "to" => to}, _pid) do
    teams = Enum.map(state.teams, & &1["name"])
    row = Enum.find(state.artifacts, &(&1["id"] == id))
    refuse = fn code, name, reason -> {{:error, code, name, %{"reason" => reason}}, state} end

    case {row, to} do
      {nil, _to} ->
        {{:error, -32_005, "not_found", %{"id" => id}}, state}

      {%{"mine" => true, "owner_team" => team} = row, "me"} when is_binary(team) ->
        if row["may_transfer"] == true do
          moved = Map.merge(row, %{"owner_team" => nil, "may_transfer" => true})
          {artifact(state, "artifact.get", moved, %{}), replace_artifact(state, moved)}
        else
          refuse.(
            -32_004,
            "forbidden",
            "only an administrator of team #{team}, or a platform administrator, takes an artifact back from the team"
          )
        end

      {%{"mine" => true}, "me"} ->
        refuse.(
          -32_602,
          "invalid_params",
          "this artifact is not a team's, so there is nothing to take back"
        )

      {%{"mine" => true} = row, "team:" <> team} ->
        if team in teams do
          moved = Map.merge(row, %{"owner_team" => team, "may_transfer" => true})
          {artifact(state, "artifact.get", moved, %{}), replace_artifact(state, moved)}
        else
          refuse.(
            -32_004,
            "forbidden",
            "you are not in team #{team}; yours are #{Enum.join(teams, ", ")}"
          )
        end

      {_row, "team:" <> _team} ->
        refuse.(-32_004, "forbidden", "only its owner gives an artifact to a team")

      {_row, to} ->
        refuse.(-32_602, "invalid_params", "to is me or team:<name>, not #{inspect(to)}")
    end
  end

  defp dispatch(state, _kind, method, %{"id" => id} = params, _pid)
       when method in ~w(artifact.get artifact.open artifact.read artifact.files artifact.share) do
    case Enum.find(state.artifacts, &(&1["id"] == id)) do
      nil -> {{:error, -32_005, "not_found", %{"id" => id}}, state}
      row -> {artifact(state, method, row, params), state}
    end
  end

  # The person's own memory and who wrote it, and the levels above it.
  defp dispatch(state, _kind, "me.memory", params, _pid) do
    own =
      state
      |> own_document()
      |> then(fn own ->
        if params["blame"] == true,
          do:
            Map.put(
              own,
              "lines",
              own["text"]
              |> String.split("\n")
              |> Enum.map(&%{"text" => &1, "version" => own["version"], "by" => "alice"})
            ),
          else: own
      end)

    documents =
      state.memory ++
        [own |> Map.take(~w(version text changed_by changed_at)) |> Map.put("scope", "user")]

    # Asked with entries, as a client's screen asks it: each level's entries with who last
    # changed it, when and in how many sessions it was used, and the person's roles.
    answer =
      if params["entries"] == true,
        do: %{
          "documents" => Enum.map(documents, &with_entries/1),
          "user" => with_entries(own),
          "roles" => state.memory_roles
        },
        else: %{"documents" => documents, "user" => own}

    {{:ok, answer |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()}, state}
  end

  # A level of the organisation's memory, as the plane answers its admin methods to the
  # person: a platform admin the organisation's, a team's admins theirs, anybody else the
  # plane's sentence. A save is over the version read and writes an audit row.
  defp dispatch(state, _kind, "admin.memory." <> _ = method, params, _pid)
       when method in ["admin.memory.get", "admin.memory.preview", "admin.memory.put"] do
    alias Troupe.Protocol.Memory.Entries

    roles = state.plane_roles || state.memory_roles || %{}
    scope = params["scope"]
    name = params["name"]
    doc = Enum.find(state.memory, &(&1["scope"] == scope and &1["name"] == name))

    may? =
      roles["platform_admin"] == true or
        (scope == "team" and name in List.wrap(roles["team_admin"]))

    cond do
      method == "admin.memory.get" ->
        {{:ok,
          %{
            "scope" => scope,
            "name" => name,
            "version" => doc && doc["version"],
            "text" => (doc && doc["text"]) || "",
            "versions" => [
              %{"version" => doc && doc["version"], "changed_by" => doc && doc["changed_by"]}
            ]
          }}, state}

      not may? and scope == "organisation" ->
        {{:error, -32_004, "forbidden",
          %{
            "required_role" => "platform_admin",
            "reason" => "only a platform administrator changes the organisation's memory"
          }}, state}

      not may? ->
        {{:error, -32_004, "forbidden",
          %{
            "required_role" => "team_admin",
            "reason" =>
              "only #{name}'s team admins and the platform administrators change #{name}'s memory"
          }}, state}

      method == "admin.memory.preview" ->
        {{:ok,
          %{
            "version" => doc && doc["version"],
            "effect" => "Its sessions read it from their next turn.",
            "readers" => %{
              "version" => 0,
              "behind" => 0,
              "sessions" => [
                %{"session_id" => "s-1"},
                %{"session_id" => "s-2"},
                %{"session_id" => "s-3"}
              ]
            }
          }}, state}

      params["version"] != ((doc && doc["version"]) || 0) ->
        {{:error, -32_006, "conflict",
          %{
            "version" => (doc && doc["version"]) || 0,
            "reason" =>
              "#{scope} was saved by somebody else since; version #{(doc && doc["version"]) || 0} is in force now"
          }}, state}

      true ->
        {:ok, entries} = Entries.cast(params["entries"])
        text = Entries.render(entries)
        from = (doc && doc["version"]) || 0

        now = %{
          "scope" => scope,
          "name" => name,
          "version" => from + 1,
          "text" => text,
          "changed_by" => "alice"
        }

        memory = Enum.reject(state.memory, &(&1 == doc)) ++ [now]
        subject = if scope == "team", do: "team/#{name}", else: scope

        row = %{
          "action" => "memory.put",
          "actor" => "alice",
          "subject" => subject,
          "version" => %{"from" => from, "to" => from + 1}
        }

        {{:ok,
          %{
            "document" => %{"version" => from + 1},
            "changes" => %{"version" => %{"from" => from, "to" => from + 1}}
          }}, %{state | memory: memory, memory_audit: [row | state.memory_audit]}}
    end
  end

  # The document as entries, which the plane writes as sections in their order.
  defp dispatch(state, kind, "me.memory.put", %{"entries" => entries, "version" => base}, pid) do
    {:ok, entries} = Troupe.Protocol.Memory.Entries.cast(entries)
    text = Troupe.Protocol.Memory.Entries.render(entries)
    dispatch(state, kind, "me.memory.put", %{"text" => text, "version" => base}, pid)
  end

  # What a new session in a team reads, as the plane works it out: the organisation's, the
  # team's (the first by name where none is named), the person's own, closest per topic.
  defp dispatch(state, _kind, "memory.in_effect", params, _pid) do
    alias Troupe.Protocol.Memory.Entries

    teams = state.memory |> Enum.filter(&(&1["scope"] == "team")) |> Enum.sort_by(& &1["name"])
    team = Enum.find(teams, &(&1["name"] == params["team"])) || List.first(teams)
    own = state |> own_document() |> Map.take(~w(version text)) |> Map.put("scope", "user")

    documents =
      Enum.filter(state.memory, &(&1["scope"] == "organisation")) ++ List.wrap(team) ++ [own]

    effect = documents |> Entries.levels() |> Entries.in_effect() |> Entries.effect_json()
    {{:ok, %{"team" => team && team["name"], "entries" => effect}}, state}
  end

  defp dispatch(state, _kind, "me.memory.put", %{"text" => text, "version" => base}, _pid) do
    current = own_document(state)["version"]

    if base == current do
      saved = %{
        "version" => current + 1,
        "text" => text,
        "bytes" => byte_size(text),
        "changed_by" => "alice",
        "changed_at" => "2026-10-26T10:00:00Z"
      }

      state = %{state | own_versions: [saved | state.own_versions]}
      {{:ok, %{"changed" => true, "user" => own_document(state)}}, state}
    else
      {{:error, -32_009, "conflict", %{"version" => current}}, state}
    end
  end

  # Its history: every version newest first, and two of them, as the plane answers it.
  defp dispatch(state, _kind, "me.memory.history", params, _pid) do
    text_of = fn n ->
      Enum.find_value(state.own_versions, "", &(&1["version"] == n && &1["text"]))
    end

    shown = params["version"] || own_document(state)["version"]
    against = params["against"] || shown - 1

    {{:ok,
      %{
        "versions" => Enum.map(state.own_versions, &Map.delete(&1, "text")),
        "version" => shown,
        "text" => text_of.(shown),
        "against" => against,
        "against_text" => text_of.(against)
      }}, state}
  end

  defp dispatch(state, kind, "me.memory.rollback", %{"to" => to, "version" => base}, pid) do
    text = Enum.find_value(state.own_versions, "", &(&1["version"] == to && &1["text"]))
    dispatch(state, kind, "me.memory.put", %{"text" => text, "version" => base}, pid)
  end

  defp dispatch(state, _kind, "invites.list", _params, _pid),
    do: {{:ok, %{"invites" => state.invites}}, state}

  # A person's own triggers (root #1235), where the plane has them: each row with `"mine"`
  # true is the caller's own, listed and changed; any other is refused as not theirs.
  defp dispatch(%{own_triggers: rows} = state, :plane, "trigger.own.list", _params, _pid)
       when is_list(rows),
       do:
         {{:ok,
           %{
             "triggers" => for(%{"mine" => true} = t <- rows, do: Map.delete(t, "mine")),
             "most_per_team" => 5
           }}, state}

  # A put (root #1281): a name another trigger has is refused as the plane refuses it, a
  # refusal the test set (`own_trigger_refusal`) is answered as it is, and otherwise the
  # caller's own is made, or edited where they put it.
  defp dispatch(%{own_triggers: rows} = state, :plane, "trigger.own.put", params, _pid)
       when is_list(rows) do
    existing = Enum.find(rows, &(&1["team"] == params["team"] and &1["name"] == params["name"]))

    cond do
      is_binary(state.own_trigger_refusal) ->
        {{:error, -32_602, "invalid_params", %{"reason" => state.own_trigger_refusal}}, state}

      existing && not (existing["mine"] == true and existing["kind"] == "own") ->
        reason =
          "#{params["team"]} has a trigger called #{params["name"]} already, and it is not yours; choose another name"

        {{:error, -32_006, "conflict", %{"reason" => reason}}, state}

      true ->
        row =
          Map.merge(existing || %{"id" => "trg-" <> params["name"], "enabled" => true}, %{
            "kind" => "own",
            "team" => params["team"],
            "name" => params["name"],
            "principal" => "svc:#{params["team"]}/own-alice",
            "profile" => params["profile"],
            "agent" => params["agent"],
            "cron" => params["cron"],
            "prompt" => params["prompt"],
            "allow" => params["allow"] || [],
            "budget_micros" => params["budget_micros"],
            "next_run_at" => "2026-11-30T07:00:00Z",
            "last_run" => nil,
            "mine" => true
          })

        rows =
          if existing,
            do: Enum.map(rows, &if(&1 == existing, do: row, else: &1)),
            else: rows ++ [row]

        {{:ok, %{"trigger" => Map.delete(row, "mine"), "created" => is_nil(existing)}},
         %{state | own_triggers: rows}}
    end
  end

  # Run now (root #1490): the caller's own, on and with no run going, starts one run; any
  # other is refused as the plane refuses it.
  # Its runs' records, a test's own: the row's `"runs"`.
  defp dispatch(
         %{own_triggers: rows} = state,
         :plane,
         "trigger.own.runs",
         %{"trigger" => ref},
         _pid
       )
       when is_list(rows) do
    runs = Enum.find_value(rows, [], &(ref in [&1["id"], &1["name"]] && (&1["runs"] || [])))
    {{:ok, %{"runs" => runs, "made_from_session" => nil}}, state}
  end

  defp dispatch(%{own_triggers: rows} = state, :plane, "trigger.own.run", %{"trigger" => ref}, _pid)
       when is_list(rows) do
    case Enum.find(rows, &(ref in [&1["id"], &1["name"], "#{&1["team"]}/#{&1["name"]}"])) do
      nil ->
        {{:error, -32_005, "not_found", %{"trigger" => ref}}, state}

      %{"mine" => false} = theirs ->
        reason = "#{theirs["team"]}/#{theirs["name"]} runs as #{theirs["principal"]}"
        {{:error, -32_004, "forbidden", %{"reason" => reason}}, state}

      %{"enabled" => false} ->
        reason = "it is switched off; switch it on to run it"
        {{:error, -32_004, "forbidden", %{"reason" => reason}}, state}

      %{"last_run" => %{"state" => "running"} = going} ->
        reason = "a run of it is still going, and a trigger of yours runs one at a time"

        {{:error, -32_006, "conflict", %{"reason" => reason, "session_id" => going["session_id"]}},
         state}

      mine ->
        session = "s-ran-" <> mine["name"]

        run = %{
          "fired_at" => "2026-12-08T09:00:00Z",
          "state" => "running",
          "session_id" => session
        }

        now = %{mine | "last_run" => run}
        rows = Enum.map(rows, &if(&1 == mine, do: now, else: &1))

        answer = %{
          "run" => Map.merge(run, %{"id" => "run-1", "source" => "manual"}),
          "session_id" => session,
          "state" => "created",
          "trigger" => Map.delete(now, "mine")
        }

        {{:ok, answer}, %{state | own_triggers: rows}}
    end
  end

  defp dispatch(%{own_triggers: rows} = state, :plane, method, %{"trigger" => ref}, _pid)
       when is_list(rows) and
              method in ["trigger.own.disable", "trigger.own.enable", "trigger.own.delete"] do
    case Enum.find(rows, &(ref in [&1["id"], &1["name"], "#{&1["team"]}/#{&1["name"]}"])) do
      nil ->
        {{:error, -32_005, "not_found", %{"trigger" => ref}}, state}

      %{"mine" => false} = theirs ->
        reason =
          "#{theirs["team"]}/#{theirs["name"]} runs as #{theirs["principal"]}, not as your own " <>
            "principal; a team admin of #{theirs["team"]} switches it off or removes it"

        {{:error, -32_004, "forbidden", %{"reason" => reason}}, state}

      mine when method == "trigger.own.delete" ->
        {{:ok, %{"team" => mine["team"], "name" => mine["name"], "deleted" => true}},
         %{state | own_triggers: List.delete(rows, mine)}}

      mine ->
        on = method == "trigger.own.enable"
        now = %{mine | "enabled" => on, "next_run_at" => if(on, do: "2026-11-30T06:00:00Z")}
        rows = Enum.map(rows, &if(&1 == mine, do: now, else: &1))
        {{:ok, %{"trigger" => Map.delete(now, "mine")}}, %{state | own_triggers: rows}}
    end
  end

  defp dispatch(%{person_connections: rows} = state, _kind, "me.connections.list", _params, _pid)
       when is_list(rows),
       do: {{:ok, %{"connections" => rows}}, state}

  defp dispatch(
         %{person_connections: rows} = state,
         _kind,
         "me.connections.delete",
         %{"slot" => slot},
         _pid
       )
       when is_list(rows) do
    rows =
      Enum.map(rows, fn
        %{"slot" => ^slot} = c -> %{c | "connected" => false, "updated_at" => nil}
        c -> c
      end)

    {{:ok, %{"slot" => slot, "connected" => false}}, %{state | person_connections: rows}}
  end

  defp dispatch(%{notifications: %{} = answer} = state, _kind, "me.notifications", _params, _pid),
    do: {{:ok, answer}, state}

  defp dispatch(state, _kind, _method, _params, _pid),
    do: {{:error, -32_601, "method not found"}, state}

  defp own_document(%{own_versions: [newest | _]}),
    do: Map.merge(%{"limit" => 8192, "bytes" => byte_size(newest["text"])}, newest)

  defp own_document(_state), do: %{"version" => 0, "text" => "", "bytes" => 0, "limit" => 8192}

  # A document's entries as the plane answers them: each with the version, who saved it,
  # when, and in how many sessions it was used.
  defp with_entries(document) do
    entries =
      (document["text"] || "")
      |> Troupe.Protocol.Memory.Entries.parse()
      |> Enum.map(
        &Map.merge(&1, %{
          "version" => document["version"],
          "by" => document["changed_by"] || "lead@example.test",
          "at" => "2026-10-26T08:00:00Z",
          "used" => 3
        })
      )

    Map.put(document, "entries", entries)
  end

  @doc "The audit rows the fake plane's memory saves wrote, newest first."
  @spec memory_audit(pid()) :: [map()]
  def memory_audit(remote), do: GenServer.call(remote, :memory_audit)

  @doc "The memory documents the fake plane holds now."
  @spec memory(pid()) :: [map()]
  def memory(remote), do: GenServer.call(remote, :memory)

  defp replace_artifact(state, moved),
    do: %{
      state
      | artifacts: Enum.map(state.artifacts, &if(&1["id"] == moved["id"], do: moved, else: &1))
    }

  @doc "Saves a level of the organisation's memory as another administrator would, so the next save over the old version conflicts."
  @spec save_level(pid(), String.t(), String.t() | nil, String.t()) :: :ok
  def save_level(remote, scope, name, text),
    do: GenServer.call(remote, {:save_level, scope, name, text})

  defp artifact(_state, "artifact.get", row, _params),
    do:
      {:ok,
       Map.put_new(row, "versions", [
         %{"n" => row["version"], "published_by" => %{"display_name" => "Bea"}}
       ])}

  defp artifact(state, "artifact.open", row, params),
    do:
      {:ok,
       %{
         "url" =>
           "http://127.0.0.1:#{state.port}/enter?ticket=t-#{row["id"]}-#{params["version"] || "current"}",
         "expires_in" => 60
       }}

  defp artifact(state, "artifact.read", row, params) do
    case state.artifact_texts[row["id"]] do
      nil ->
        {:error, -32_602, "invalid_params",
         %{"reason" => "#{row["id"]} is not text, so it is not one to edit here"}}

      text ->
        {:ok,
         %{
           "id" => row["id"],
           "version" => params["version"] || row["version"],
           "path" => "index.md",
           "text" => text
         }}
    end
  end

  # A version's files for a session's workspace, as the plane answers a
  # daemon's `fs.upload` with `artifact`: its text as one file, `index.md`, in base64.
  defp artifact(state, "artifact.files", row, params) do
    case state.artifact_texts[row["id"]] do
      nil ->
        {:error, -32_005, "not_found", %{"id" => row["id"]}}

      text ->
        {:ok,
         %{
           "id" => row["id"],
           "title" => row["title"],
           "version" => params["version"] || row["version"],
           "files" => [
             %{
               "path" => "index.md",
               "content_type" => "text/markdown",
               "bytes" => Base.encode64(text)
             }
           ]
         }}
    end
  end

  defp artifact(state, "artifact.share", %{"mine" => true} = row, params),
    do:
      {:ok,
       %{
         "token" => "tok",
         "url" => "http://127.0.0.1:#{state.port}/s/tok-#{row["id"]}-#{params["role"]}"
       }}

  defp artifact(_state, "artifact.share", _row, _params),
    do: {:error, -32_003, "forbidden", %{"reason" => "only its owner makes links to it"}}

  @doc "Saves the person's own memory as another machine would, so the next save over the old version conflicts."
  @spec save_own(pid(), String.t()) :: :ok
  def save_own(remote, text), do: GenServer.call(remote, {:save_own, text})

  defp pod_agent do
    %{
      "name" => "build",
      "description" => "The team's build agent.",
      "source" => "bundle",
      "layer" => "bundle",
      # Where it comes from and with which profile, as a worker answers since root #594.
      "origin" => "Your organisation's",
      "profile" => "code",
      "editable" => false,
      "editable_reason" =>
        "On the platform the agents come from the profile's bundle and are read-only here.",
      "overrides" => [],
      "model" => nil,
      "tool_count" => 19,
      "read_only" => false,
      "max_turns" => nil,
      "worktree" => false,
      "available" => true,
      "reason" => nil,
      "notes" => []
    }
  end

  # A pod answers `not_found` for a session it does not hold, before it runs anything:
  # one that went dormant there, or that the plane placed on another pod.
  defp held_elsewhere(state, :worker, method, params, pid) do
    sid =
      case {method, params} do
        {"subscribe", %{"topic" => "session:" <> id}} -> id
        {_method, %{"session_id" => id}} when is_binary(id) -> id
        _other -> nil
      end

    with id when is_binary(id) <- sid,
         %{worker: worker} <- state.sessions[id],
         %{path: path} <- state.connections[pid] do
      if Map.get(state.holders, id, worker) == worker_name(path), do: nil, else: id
    else
      _unknown -> nil
    end
  end

  defp held_elsewhere(_state, _kind, _method, _params, _pid), do: nil

  defp worker_name("/worker/" <> name), do: name
  defp worker_name(path), do: path

  ## Events

  defp append(state, session_id, type, data, opts) do
    seq = (state.seq[session_id] || 0) + 1

    event =
      %{
        "seq" => seq,
        "prev_hash" => "h#{seq - 1}",
        "ts" => 1_700_000_000_000 + seq,
        "actor" => Keyword.get(opts, :actor, "alice"),
        "agent" => Keyword.get(opts, :agent, agent_of(state, session_id)),
        "type" => type,
        "data" => data
      }
      |> put_command(Keyword.get(opts, :command_id))

    state = %{state | seq: Map.put(state.seq, session_id, seq)}

    state =
      case Map.fetch(state.sessions, session_id) do
        {:ok, session} ->
          put_in(state.sessions[session_id], %{session | events: session.events ++ [event]})

        :error ->
          state
      end

    {event, state}
  end

  # Every event goes out the way the worker sends it: an `event` notification whose
  # params name the topic and the session and carry the event itself, ephemerals
  # included (they say so with `"ephemeral": true`).
  defp notification(session_id, event) do
    %{
      "jsonrpc" => "2.0",
      "method" => "event",
      "params" => %{
        "topic" => "session:" <> session_id,
        "session_id" => session_id,
        "event" => event
      }
    }
  end

  defp put_command(event, nil), do: event
  defp put_command(event, command_id), do: Map.put(event, "command_id", command_id)

  defp push(state, session_id, message) do
    for {pid, topic} <- state.subscriptions, topic == session_id, do: send(pid, {:push, message})
    :ok
  end

  defp drop_subscriptions(state, session_id) do
    subscriptions =
      state.subscriptions
      |> Enum.reject(fn {_pid, topic} -> topic == session_id end)
      |> Map.new()

    %{state | subscriptions: subscriptions}
  end

  defp session_of(state, pid) do
    case Map.get(state.subscriptions, pid) do
      topic when is_binary(topic) -> topic
      _ -> state.sessions |> Map.keys() |> List.first()
    end
  end

  defp agent_of(state, session_id) do
    case Map.get(state.sessions, session_id) do
      %{profile: profile} -> profile <> "-1"
      _ -> "code-1"
    end
  end

  # An archived session is listed only when archived ones are asked for, and then alone.
  defp matches?(session, params) do
    (params["team"] in [nil, session.team] or params["team"] == "") and
      params["state"] in [nil, session.state, ""] and
      Map.get(session, :archived, false) == (params["archived"] == true)
  end

  defp summary(session) do
    %{
      "id" => session.id,
      "title" => session.title,
      "owner" => session.owner,
      "team" => session.team,
      "profile" => session.profile,
      "state" => session.state,
      "status" => session.status,
      "failed_reason" => Map.get(session, :failed_reason),
      "tokens" => session.tokens,
      "cost" => session.cost,
      "updated_at" => session.updated_at,
      "visibility" => Map.get(session, :visibility, "team"),
      "lifespan" => Map.get(session, :lifespan, "normal"),
      "sensitive" => Map.get(session, :sensitive),
      "erases_at" => if(Map.get(session, :lifespan) == "throwaway", do: "2099-01-01T00:00:00Z"),
      "archived" => Map.get(session, :archived, false)
    }
  end

  # A create the plane takes: the session made, placed or waiting for a place.
  # A mark by hand, as the plane writes it: now, by the person signed in.
  defp hand_mark(state),
    do: %{
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "by" => state.principal["sub"],
      "how" => "person"
    }

  # A share of a sensitive session its profile refuses (`deny`) or holds for a team
  # administrator (`ask`), as the plane answers each (root #1239); nothing is applied.
  defp sensitive_share(state, %{sharing: "deny"} = session, _kind, _params) do
    reason =
      "This session is sensitive and #{session.profile} does not allow sharing it outside " <>
        "the people who already read it"

    {{:error, -32_004, "forbidden", %{"reason" => reason, "setting" => "sensitive.sharing"}}, state}
  end

  defp sensitive_share(state, session, kind, params) do
    request = %{
      "id" => "share-" <> Base.encode16(:crypto.strong_rand_bytes(3), case: :lower),
      "session_id" => session.id,
      "team" => session.team,
      "kind" => kind,
      "params" => params,
      "requested_by" => state.principal["sub"],
      "state" => "pending"
    }

    answer = %{
      "waiting" => true,
      "reason" =>
        "This session is sensitive, so sharing it wider is waiting on a team administrator: " <>
          "the people who read it now go on reading it",
      "share_request" => request
    }

    {{:ok, answer}, Map.update(state, :share_requests, [request], &(&1 ++ [request]))}
  end

  defp create(state, id, params, free) do
    waits? = free == 0

    session =
      session(
        id: id,
        title: params["title"] || params["prompt"] || "new session",
        team: params["team"] || "core",
        profile: params["profile"] || "code",
        state: if(waits?, do: "pending", else: "active")
      )
      |> normalise()
      |> Map.put(:agent, params["agent"])
      # As the plane keeps it: what the create said, else its own default.
      |> Map.put(:visibility, params["visibility"] || "private")
      |> Map.put(:repositories, Enum.map(List.wrap(params["repositories"]), &repository_name/1))
      # `sensitive: true` marks it from its start, as its owner's (root #1239).
      |> Map.put(:sensitive, if(params["sensitive"] == true, do: hand_mark(state)))

    state = put_in(state.sessions[id], session)

    if waits?,
      do: {{:ok, waiting_for(id, session.profile)}, state},
      else:
        {{:ok,
          %{
            "session_id" => id,
            "endpoint" => endpoint(state, session.worker),
            "token" => token(id),
            "repositories" => repository_rows(session.repositories)
          }}, state}
  end

  # The live plane's rows: pods and micros rather than a verdict and a price,
  # and no team on a session.
  # How full a profile is: the free places it says, its ceiling, and how many run on it.
  defp room_of(nil, _state), do: {1, nil, 0}

  defp room_of(profile, state) do
    free = get_in(profile, ["capacity", "free"]) || 1

    running =
      Enum.count(
        Map.values(state.sessions),
        &(&1.profile == profile["name"] and &1.state == "active")
      )

    {free, profile["max_sessions"], running}
  end

  defp waiting_for(id, profile, activation_error \\ nil)

  defp waiting_for(id, profile, nil),
    do: %{
      "session_id" => id,
      "epoch" => 1,
      "state" => "pending",
      "mode" => "waiting",
      "profile" => profile,
      "reason" => "waiting for a free place on #{profile}",
      "retry_after_ms" => 50
    }

  # Its pods could not wake it (root #1459): waiting for its next try, said with what failed.
  defp waiting_for(id, profile, %{} = error),
    do:
      Map.merge(waiting_for(id, profile, nil), %{
        "step" => "not_woken",
        "reason" => "could not wake it: #{error["message"]}",
        "activation_error" => error,
        "retry_after_ms" => 60_000
      })

  defp no_place?(state, name) do
    profile = Enum.find(state.profiles, &(&1["name"] == name))
    profile != nil and elem(room_of(profile, state), 0) == 0
  end

  defp opened(state, id, params) do
    state =
      if params["mode"] == "activate",
        do: put_in(state.sessions[id][:state], "active"),
        else: state

    session = state.sessions[id]

    {{:ok,
      %{
        "endpoint" => endpoint(state, session.worker),
        "token" => token(id),
        "state" => session.state,
        "profile" => session.profile,
        "team" => session.team,
        "title" => session.title,
        "role" => if(session.owner == state.principal["sub"], do: "owner", else: "collaborator"),
        "visibility" => Map.get(session, :visibility, "private"),
        "repositories" => repository_rows(Map.get(session, :repositories, [])),
        "activation_error" => Map.get(session, :activation_error)
      }}, state}
  end

  defp offered_agents(state, profile) do
    case Enum.find(state.profiles, &(&1["name"] == profile)) do
      %{"agents" => agents} -> Enum.map(agents, &if(is_map(&1), do: &1["name"], else: &1))
      _none -> []
    end
  end

  defp granted(state), do: Enum.reject(state.profiles, &(&1["granted"] == false))

  # `profile.get`'s answer from a profile's fields, as the plane composes it: its agents
  # and those it or the team's grant leaves out, its rules (always the profile's: a pod
  # reads no organisation layer), each MCP server with the identity it runs as
  # (`credential_mode`), whether it asks (`permission`) and its tools, its limits and
  # budgets, and what the bundle's author wrote (`about`, on it and on a server, null where
  # unsaid). `reach` is the egress hosts, the model's host and each offered server's,
  # sorted and once each. The team is the one named, else the caller's one team, else
  # null with several; `terms` is null. A field the profile does not have is null, as the
  # plane leaves what it cannot say.
  defp profile_view(profile, state, team) do
    teams = profile["teams"] || Enum.map(state.teams, & &1["id"])
    servers = profile["mcp_servers"] || []
    model = profile["model"]

    reach =
      if profile["egress"] do
        hosts = for server <- servers, server["offered"] != false, do: server["host"]

        (profile["egress"] ++ [model && model["host"] | hosts])
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort()
      end

    %{"free" => free, "total" => total} = profile["capacity"] || %{"free" => nil, "total" => nil}
    limits = profile["limits"] || %{}

    %{
      "name" => profile["name"],
      "about" => profile["about"],
      "channel" => profile["channel"] || "stable",
      "bundle_version" => profile["bundle_version"] || "1",
      "bundle_hash" => profile["bundle_hash"],
      "team" =>
        cond do
          team -> team
          length(teams) == 1 -> hd(teams)
          true -> nil
        end,
      "teams" => teams,
      "model" =>
        model ||
          %{"model" => nil, "small_model" => nil, "provider" => nil, "host" => nil, "key" => nil},
      "agents" => profile["agents"] || [],
      "functions" => profile["functions"] || [],
      "agents_not_here" => profile["excluded_agents"] || [],
      "skills" => profile["skills"] || [],
      "tools" => %{
        "rules" => profile["rules"] || [],
        "mcp" =>
          for server <- servers do
            %{
              "name" => server["name"],
              "host" => server["host"],
              "access" => server["credential_mode"],
              "permission" => server["permission"] || "auto",
              "tools" => server["tools"] || "all",
              "offered" => server["offered"] != false,
              "why" => if(server["offered"] == false, do: server["why"] || "grant"),
              "about" => server["about"]
            }
          end
      },
      "reach" => reach,
      "limits" => %{
        "sessions_per_pod" => limits["sessions_per_pod"],
        "max_sessions" => limits["max_sessions"],
        "capacity" => total,
        "active_sessions" => if(is_integer(total) and is_integer(free), do: total - free),
        "budgets" =>
          Map.merge(%{"profile" => nil, "team" => nil, "you" => nil}, profile["budgets"] || %{})
      },
      "terms" => nil
    }
  end

  defp live_profile(profile) do
    %{"free" => free, "total" => total} = profile["capacity"]

    {pods, healthy} =
      case profile["health"] do
        "ok" -> {1, 1}
        "degraded" -> {2, 1}
        _down -> {1, 0}
      end

    %{
      "name" => profile["name"],
      # `gone` pods besides, as the plane lists one the operator removed until it forgets it.
      "pods" =>
        List.duplicate(%{"pod" => profile["name"] <> "-0", "healthy" => healthy > 0}, pods) ++
          List.duplicate(
            %{"pod" => profile["name"] <> "-gone", "healthy" => true, "gone" => true},
            profile["gone"] || 0
          ),
      "capacity" => total,
      "active_sessions" => total - free,
      "healthy_pods" => healthy,
      "max_sessions" => profile["max_sessions"],
      # How many GitHub repositories a session there holds; null for a profile with no
      # spec.github, which offers none (root #1207).
      "max_repositories" => profile["max_repositories"],
      "teams" => profile["teams"],
      "channel" => "stable",
      "bundle_version" => "1",
      "agents" => Enum.map(profile["agents"] || [%{"name" => "code"}], & &1["name"])
    }
  end

  defp live_summary(session) do
    %{
      "id" => session.id,
      "owner" => session.owner,
      "profile" => session.profile,
      "state" => session.state,
      "status" => session.status,
      "title" => session.title,
      "agent" => Map.get(session, :agent),
      "failed_reason" => Map.get(session, :failed_reason),
      "last_active_at" => session.updated_at,
      "cost_micros" => session.cost && round(session.cost * 1_000_000),
      "pending_approvals" => 0,
      "your_role" => "owner",
      # One of the person's own private sessions, listed beside the team's.
      "kind" => Map.get(session, :kind, "team"),
      # Who may open a pod session: a seeded one is the team's.
      "visibility" => Map.get(session, :visibility, "team"),
      "lifespan" => Map.get(session, :lifespan, "normal"),
      "sensitive" => Map.get(session, :sensitive),
      "erases_at" => if(Map.get(session, :lifespan) == "throwaway", do: "2099-01-01T00:00:00Z"),
      "device" => Map.get(session, :device),
      "archived" => Map.get(session, :archived, false)
    }
  end

  defp repository_name(%{"owner" => owner, "name" => name}), do: "#{owner}/#{name}"
  defp repository_name(name), do: name

  defp repositories_change(state, id, session, "session.repository.add", full, held) do
    cap = Map.get(session, :max_repositories, 3)

    cond do
      Enum.any?(held, &(String.downcase(&1) == String.downcase(full))) ->
        {{:error, -32_602, "invalid_params",
          %{"field" => "repository", "reason" => "the session holds #{full} already"}}, state}

      length(held) >= cap ->
        reason =
          "a session on the profile #{session.profile} holds at most #{cap} repositories " <>
            "(spec.github.maxRepositories)"

        {{:error, -32_602, "invalid_params", %{"field" => "repository", "reason" => reason}}, state}

      true ->
        repositories_changed(state, id, session, held ++ [full], "attached", full)
    end
  end

  defp repositories_change(state, id, session, "session.repository.remove", full, held) do
    cond do
      full not in held ->
        {{:error, -32_602, "invalid_params",
          %{"field" => "repository", "reason" => "this session holds no repository #{full}"}},
         state}

      session[:pushing] == full ->
        {{:error, -32_006, "conflict",
          %{"reason" => "busy", "detail" => "#{full} has a push, a pull request or a CI read going"}},
         state}

      true ->
        repositories_changed(state, id, session, held -- [full], "detached", full)
    end
  end

  defp repositories_changed(state, id, session, now, action, full) do
    state = put_in(state.sessions[id], Map.put(session, :repositories, now))

    data = %{
      "action" => action,
      "repository" => full,
      "path" => full,
      "by" => state.principal["sub"],
      "by_name" => state.principal["name"],
      "repositories" =>
        Enum.map(
          repository_rows(now),
          &%{"repository" => repository_name(&1), "path" => &1["path"], "ref" => nil}
        )
    }

    {event, state} = append(state, id, "session_repository_changed", data, [])
    push(state, id, notification(id, event))
    {{:ok, pod_row(state.sessions[id], state.principal["sub"])}, state}
  end

  # A session's repositories as the plane's row has them, the first at the root.
  defp repository_rows(names) do
    names
    |> Enum.with_index()
    |> Enum.map(fn {full, i} ->
      [owner, name] = String.split(full, "/", parts: 2)

      %{
        "owner" => owner,
        "name" => name,
        "ref" => nil,
        "path" => if(i == 0, do: ".", else: full),
        "github" => nil
      }
    end)
  end

  defp pod_row(session, me) do
    session
    |> live_summary()
    |> Map.merge(%{
      "repositories" => repository_rows(Map.get(session, :repositories, [])),
      "visibility" => Map.get(session, :visibility, "private"),
      "lifespan" => Map.get(session, :lifespan, "normal"),
      "sensitive" => Map.get(session, :sensitive),
      "erases_at" => if(Map.get(session, :lifespan) == "throwaway", do: "2099-01-01T00:00:00Z"),
      "team" => session.team,
      "your_role" => if(session.owner == me, do: "owner", else: "collaborator"),
      "bundle_version" => Map.get(session, :bundle_version, 3),
      "bundle_channel" => "stable",
      "bundle_current" => Map.get(session, :bundle_current, 3),
      "bundle_raise_to" => Map.get(session, :bundle_raise_to)
    })
  end

  defp normalise(session) do
    session
    |> Map.put_new(:events, [])
    |> Map.update!(:events, &Enum.with_index(&1, 1))
    |> Map.update!(:events, fn events ->
      Enum.map(events, fn {event, seq} ->
        event
        |> Map.put_new("seq", seq)
        |> Map.put_new("ts", 1_700_000_000_000 + seq)
        |> Map.put_new("actor", "alice")
        |> Map.put_new("agent", (session[:profile] || "code") <> "-1")
        |> Map.put_new("prev_hash", "h#{seq - 1}")
        |> Map.put_new("data", %{})
      end)
    end)
  end

  defp highest(events), do: events |> Enum.map(& &1["seq"]) |> Enum.max(fn -> 0 end)

  defp endpoint(state, worker), do: "ws://127.0.0.1:#{state.port}/worker/#{worker}"

  # The client never verifies a session token; it only reads `exp`. So this is a
  # JWT in shape and nothing more.
  defp token(session_id) do
    header = Base.url_encode64(Jason.encode!(%{alg: "none", typ: "JWT"}), padding: false)

    claims =
      Base.url_encode64(
        Jason.encode!(%{
          sub: "alice",
          sid: session_id,
          exp: System.system_time(:second) + 900
        }),
        padding: false
      )

    header <> "." <> claims <> ".x"
  end

  ## HTTP (discovery, OIDC, device flow, the exchange door)

  @id_token "id-token-alice"

  # The POST transport, as the live plane speaks it: `/rpc` takes the plane token
  # `/auth/exchange` minted and nothing else, an unauthenticated call is a 401
  # whose body is still a JSON-RPC error object, and there is no `initialize`.
  defp http(state, "POST", "/rpc", headers, body) do
    case Jason.decode(body) do
      {:ok, %{"method" => method, "id" => id} = request} ->
        params = Map.get(request, "params", %{})
        state = %{state | calls: [{method, params} | state.calls]}

        cond do
          state.exchange? and not plane_token?(state, headers) ->
            error = %{
              "code" => -32_003,
              "message" => "unauthenticated",
              "data" => %{"reason" => "bad_signature"}
            }

            {:reply, {401, %{"jsonrpc" => "2.0", "id" => id, "error" => error}}, state}

          method == "initialize" and is_nil(state.client_versions) ->
            error = %{
              "code" => -32_601,
              "message" => "method not found",
              "data" => %{"method" => method}
            }

            {:reply, {200, %{"jsonrpc" => "2.0", "id" => id, "error" => error}}, state}

          true ->
            # A failure `fail_next/5` injected answers here too, as over the socket.
            answer =
              case Map.pop(state.failures, method) do
                {{code, message, data, times}, failures} ->
                  failures =
                    if times > 1,
                      do: Map.put(failures, method, {code, message, data, times - 1}),
                      else: failures

                  reply = if data, do: {:error, code, message, data}, else: {:error, code, message}
                  {reply, %{state | failures: failures}}

                {nil, _failures} ->
                  dispatch(state, :plane, method, params, self())
              end

            case answer do
              {{:ok, result}, state} ->
                {:reply, {200, %{"jsonrpc" => "2.0", "id" => id, "result" => result}}, state}

              {{:error, code, message}, state} ->
                error = %{"code" => code, "message" => message}
                {:reply, {200, %{"jsonrpc" => "2.0", "id" => id, "error" => error}}, state}

              {{:error, code, message, data}, state} ->
                error = %{"code" => code, "message" => message, "data" => data}
                {:reply, {200, %{"jsonrpc" => "2.0", "id" => id, "error" => error}}, state}
            end
        end

      _ ->
        {:reply, {400, %{"error" => "bad request"}}, state}
    end
  end

  # `POST /auth/exchange {id_token}` → a plane token, as the live plane does it.
  # A fake started with `exchange: false` has no such door, like the contract's.
  defp http(%{exchange?: false} = state, "POST", "/auth/exchange", _headers, _body),
    do: {:reply, {404, %{"error" => "not_found"}}, state}

  defp http(state, "POST", "/auth/exchange", _headers, body) do
    case Jason.decode(body) do
      {:ok, %{"id_token" => @id_token} = params} ->
        token = "plane-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

        state = %{
          state
          | calls: [{"auth.exchange", params} | state.calls],
            plane_tokens: MapSet.put(state.plane_tokens, token)
        }

        body = %{
          "token" => token,
          "expires_at" => System.system_time(:second) + state.plane_token_ttl,
          "subject" => state.principal["sub"],
          "display_name" => state.principal["name"],
          "teams" => Enum.map(state.teams, & &1["name"]),
          "profiles" => Enum.map(state.profiles, & &1["name"])
        }

        {:reply, {200, body}, state}

      _ ->
        {:reply, {401, %{"error" => "unauthenticated", "reason" => "bad_signature"}}, state}
    end
  end

  defp http(state, method, path, _headers, body), do: http(state, method, path, body)

  # As the plane signs its version policy (#657), where `sign/1` gave it a key.
  defp signed(state, answer, body, kind \\ "client_versions")

  defp signed(%{signing: nil}, answer, _body, _kind), do: answer

  defp signed(%{signing: %{public: public, secret: secret}}, answer, body, kind) do
    alias Troupe.Protocol.PlaneSignature
    document = PlaneSignature.document(kind, body)
    signature = :crypto.sign(:eddsa, :none, document, [secret, :ed25519])

    Map.put(
      answer,
      "signed",
      PlaneSignature.envelope(document, signature, PlaneSignature.fingerprint(public))
    )
  end

  defp plane_token?(state, headers) do
    case Map.get(headers, "authorization", "") do
      "Bearer " <> token -> MapSet.member?(state.plane_tokens, token)
      _other -> false
    end
  end

  # Two discovery shapes, one per transport: the contract's `plane_ws`, and the
  # live deployment's `plane.rpc` path, which is JSON-RPC over POST.
  defp http(state, "GET", "/.well-known/troupe", _body) do
    base = "http://127.0.0.1:#{state.port}"

    body =
      %{
        "issuer" => base <> "/oidc",
        "client_id" => "troupe",
        "protocol_versions" => [1],
        "scopes" => ["openid", "profile", "groups", "offline_access"],
        "plane" => %{"name" => "fake", "rpc" => "/rpc", "protocol_version" => "1"}
      }
      |> then(fn body ->
        if state.transport == :websocket,
          do: Map.put(body, "plane_ws", "ws://127.0.0.1:#{state.port}/rpc"),
          else: body
      end)

    {:reply, {200, body}, state}
  end

  defp http(%{signing: nil} = state, "GET", "/.well-known/troupe-signing-key", _body),
    do: {:reply, {404, %{"error" => "not found"}}, state}

  defp http(state, "GET", "/.well-known/troupe-signing-key", _body),
    do: {:reply, {200, Troupe.Protocol.PlaneSignature.key_json(state.signing.public)}, state}

  defp http(state, "GET", "/oidc/.well-known/openid-configuration", _body) do
    base = "http://127.0.0.1:#{state.port}"

    body = %{
      "issuer" => base <> "/oidc",
      "device_authorization_endpoint" => base <> "/oidc/device/code",
      "token_endpoint" => base <> "/oidc/token",
      "grant_types_supported" => [
        "urn:ietf:params:oauth:grant-type:device_code",
        "refresh_token"
      ]
    }

    {:reply, {200, body}, state}
  end

  defp http(state, "POST", "/oidc/device/code", _body) do
    base = "http://127.0.0.1:#{state.port}"

    body = %{
      "device_code" => state.device.code,
      "user_code" => state.device.user_code,
      "verification_uri" => base <> "/device",
      "verification_uri_complete" => base <> "/device?code=" <> state.device.user_code,
      "expires_in" => 300,
      "interval" => 0
    }

    {:reply, {200, body}, state}
  end

  defp http(state, "POST", "/oidc/token", body) do
    params = URI.decode_query(body)

    cond do
      params["grant_type"] == "refresh_token" and state.refresh_broken? ->
        {:reply, {400, %{"error" => "invalid_grant"}}, state}

      params["grant_type"] == "refresh_token" ->
        {:reply, {200, tokens()},
         %{state | refresh_grants: [params["refresh_token"] | state.refresh_grants]}}

      not state.device.approved? ->
        {:reply, {400, %{"error" => "authorization_pending"}}, state}

      true ->
        {:reply, {200, tokens()}, state}
    end
  end

  defp http(state, _method, _path, _body), do: {:reply, {404, %{"error" => "not_found"}}, state}

  defp tokens do
    %{
      "access_token" => "access-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower),
      "id_token" => @id_token,
      "refresh_token" => "refresh-token",
      "token_type" => "Bearer",
      "expires_in" => 3600
    }
  end

  ## Listener

  defp accept_loop(listen, owner) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        pid = spawn(fn -> serve(socket, owner) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        accept_loop(listen, owner)

      {:error, _closed} ->
        :ok
    end
  end

  defp serve(socket, owner) do
    receive do
      :go -> :ok
    end

    case read_request(socket) do
      {:ok, method, path, headers, body} ->
        if websocket?(headers) do
          handshake(socket, path, headers, owner)
        else
          {status, body} =
            owner |> GenServer.call({:http, method, path, headers, body}) |> held(owner)

          respond(socket, status, Jason.encode!(body))
          :gen_tcp.close(socket)
        end

      :error ->
        :gen_tcp.close(socket)
    end
  end

  # The reply to a connection handler: the answer, or one `stall/2` holds, wrapped for the
  # handler to wait on. The handler is in `held` before the call can be seen in `calls/1`:
  # one that registered itself afterwards could miss the `release/1` of a test that had
  # seen the call, and wait for good.
  defp stalled(state, method, answer, pid) do
    if MapSet.member?(state.stalled, method),
      do: {:reply, {:stall, answer}, %{state | held: [pid | state.held]}},
      else: {:reply, answer, state}
  end

  # An answer `stall/2` holds: waited for until `release/1`, or until the remote is gone.
  defp held({:stall, answer}, owner) do
    ref = Process.monitor(owner)

    receive do
      :go -> answer
      {:DOWN, ^ref, :process, _pid, _reason} -> exit(:normal)
    end
  end

  defp held(answer, _owner), do: answer

  defp handshake(socket, path, headers, owner) do
    kind = if String.starts_with?(path, "/worker"), do: :worker, else: :plane

    case GenServer.call(owner, {:connected, kind, path, self()}) do
      :ok ->
        key = headers["sec-websocket-key"]
        accept = :crypto.hash(:sha, key <> @guid) |> Base.encode64()

        head =
          "HTTP/1.1 101 Switching Protocols\r\n" <>
            "upgrade: websocket\r\nconnection: Upgrade\r\n" <>
            "sec-websocket-accept: #{accept}\r\n\r\n"

        :gen_tcp.send(socket, head)
        :inet.setopts(socket, active: true)
        ws_loop(socket, owner, kind, "")

      :refused ->
        down = if kind == :worker, do: "the worker is gone", else: "plane is down"
        respond(socket, 503, Jason.encode!(%{"error" => down}))
        :gen_tcp.close(socket)
    end
  end

  defp ws_loop(socket, owner, kind, buffer) do
    receive do
      {:tcp, ^socket, data} ->
        case handle_frames(socket, owner, kind, buffer <> data) do
          {:ok, rest} -> ws_loop(socket, owner, kind, rest)
          :close -> :gen_tcp.close(socket)
        end

      {:tcp_closed, ^socket} ->
        :ok

      {:push, message} ->
        :gen_tcp.send(socket, encode_frame(Jason.encode!(message)))
        ws_loop(socket, owner, kind, buffer)

      :die ->
        :gen_tcp.close(socket)

      _other ->
        ws_loop(socket, owner, kind, buffer)
    end
  end

  defp handle_frames(socket, owner, kind, buffer) do
    case decode_frame(buffer) do
      {:ok, :text, payload, rest} ->
        answer(socket, owner, kind, payload)
        handle_frames(socket, owner, kind, rest)

      {:ok, :close, _payload, _rest} ->
        :close

      {:ok, :ping, payload, rest} ->
        :gen_tcp.send(socket, encode_frame(payload, 10))
        handle_frames(socket, owner, kind, rest)

      {:ok, _other, _payload, rest} ->
        handle_frames(socket, owner, kind, rest)

      :incomplete ->
        {:ok, buffer}
    end
  end

  defp answer(socket, owner, kind, payload) do
    case Jason.decode(payload) do
      {:ok, %{"method" => method, "id" => id} = request} ->
        params = Map.get(request, "params", %{})

        reply =
          case owner |> GenServer.call({:rpc, kind, method, params, self()}) |> held(owner) do
            {:ok, result} ->
              %{"jsonrpc" => "2.0", "id" => id, "result" => result}

            {:error, code, message} ->
              %{
                "jsonrpc" => "2.0",
                "id" => id,
                "error" => %{"code" => code, "message" => message}
              }

            {:error, code, message, data} ->
              %{
                "jsonrpc" => "2.0",
                "id" => id,
                "error" => %{"code" => code, "message" => message, "data" => data}
              }
          end

        :gen_tcp.send(socket, encode_frame(Jason.encode!(reply)))

      # The client answering a request this server sent it (`tool.invoke`).
      {:ok, %{"id" => id} = reply} when not is_map_key(reply, "method") ->
        GenServer.cast(owner, {:answered, id, reply})

      _ ->
        :ok
    end
  end

  ## HTTP and WebSocket codecs

  defp read_request(socket) do
    :inet.setopts(socket, packet: :http_bin, active: false)

    case :gen_tcp.recv(socket, 0) do
      {:ok, {:http_request, method, {:abs_path, path}, _version}} ->
        headers = read_headers(socket, %{})
        :inet.setopts(socket, packet: :raw)
        body = read_body(socket, headers)
        {:ok, to_string(method), path, headers, body}

      _ ->
        :error
    end
  end

  defp read_headers(socket, acc) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, {:http_header, _, name, _, value}} ->
        read_headers(socket, Map.put(acc, name |> to_string() |> String.downcase(), value))

      _ ->
        acc
    end
  end

  defp read_body(socket, headers) do
    case Integer.parse(Map.get(headers, "content-length", "0")) do
      {0, _} -> ""
      {length, _} -> socket |> :gen_tcp.recv(length, 5_000) |> then(&elem(&1, 1))
      :error -> ""
    end
  end

  defp websocket?(headers),
    do: String.downcase(Map.get(headers, "upgrade", "")) == "websocket"

  defp respond(socket, status, body) do
    head =
      "HTTP/1.1 #{status} #{reason(status)}\r\ncontent-type: application/json\r\n" <>
        "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n"

    :gen_tcp.send(socket, head <> body)
  end

  defp reason(200), do: "OK"
  defp reason(400), do: "Bad Request"
  defp reason(404), do: "Not Found"
  defp reason(503), do: "Service Unavailable"
  defp reason(_), do: "Status"

  # Client frames are always masked; server frames never are.
  defp decode_frame(<<fin_op, rest::binary>>) when byte_size(rest) >= 1 do
    opcode = Bitwise.band(fin_op, 0x0F)
    decode_payload(opcode, rest)
  end

  defp decode_frame(_buffer), do: :incomplete

  defp decode_payload(opcode, <<1::1, 126::7, length::16, mask::binary-4, rest::binary>>)
       when byte_size(rest) >= length,
       do: unmask(opcode, length, mask, rest)

  defp decode_payload(opcode, <<1::1, 127::7, length::64, mask::binary-4, rest::binary>>)
       when byte_size(rest) >= length,
       do: unmask(opcode, length, mask, rest)

  defp decode_payload(opcode, <<1::1, length::7, mask::binary-4, rest::binary>>)
       when length < 126 and byte_size(rest) >= length,
       do: unmask(opcode, length, mask, rest)

  defp decode_payload(_opcode, _rest), do: :incomplete

  defp unmask(opcode, length, mask, rest) do
    <<masked::binary-size(^length), tail::binary>> = rest
    {:ok, kind(opcode), apply_mask(masked, mask), tail}
  end

  defp apply_mask(payload, mask) do
    mask_bytes = :binary.bin_to_list(mask)

    payload
    |> :binary.bin_to_list()
    |> Enum.with_index()
    |> Enum.map(fn {byte, index} -> Bitwise.bxor(byte, Enum.at(mask_bytes, rem(index, 4))) end)
    |> :binary.list_to_bin()
  end

  defp kind(1), do: :text
  defp kind(2), do: :binary
  defp kind(8), do: :close
  defp kind(9), do: :ping
  defp kind(10), do: :pong
  defp kind(_other), do: :other

  defp encode_frame(payload, opcode \\ 1) do
    length = byte_size(payload)

    cond do
      length < 126 -> <<0x80 + opcode, length::8, payload::binary>>
      length < 65_536 -> <<0x80 + opcode, 126::8, length::16, payload::binary>>
      true -> <<0x80 + opcode, 127::8, length::64, payload::binary>>
    end
  end
end
