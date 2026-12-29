defmodule Troupe.Session.Approvals do
  @moduledoc """
  The permission gate for `ask` tools.

  A tool task calls `request/2` and blocks there — the *call* blocks, never the
  agent, which is free to collect other tool results meanwhile. The UI answers with
  `decide/3`. A denial comes back as a readable tool result rather than a crash, so
  the model can pick another approach.

  Callers are monitored: a tool task killed by a cancel or an agent crash is dropped
  from the pending set instead of leaving a reply nobody will ever read.

  Several clients may be watching one session, so two people can answer the same
  prompt a second apart. **First response wins**, and the second gets an
  `approval_resolved` event naming who got there first — silence would leave them
  believing they decided it.

  A session may also run with nobody to ask. `mode: :deny` is for that: every request
  is answered no on the spot, and both the request and the decision still go to the
  log, with the system as the actor, so a person reading the transcript afterwards
  sees what the agent wanted and that it was refused for want of anyone to say yes.
  The default, `:wait`, is what a session with people attached has always done.

  A request made with `always: true` is one its tool says a person must answer
  (Decision 823: `onboard_write` into the config directory), or one a per-tool rule of the
  configuration says asks (#658), which it carries as `rule`: `auto_approve` and a
  standing `allow_session` let it through no more than they would let a refusal through.

  A delegation a person asked to see first (Decision 850) is a request of its own kind,
  `tool: "delegate"` with what the gate shows under `delegation`. `auto_approve` does not
  answer it either: the person opted into seeing that agent's briefs, and a switch that
  says "do not ask me about tool calls" did not take that back. Its answer can carry more
  than a word: the agent it goes to instead (`agent`), the brief as the person edited it
  (`brief`, held to the brief's shape), or a word back to the agent that delegated
  (`reason`, with a denial). `allow_session` lets that agent run unasked for the session,
  rather than every delegation. The caller hears `{:allow, answer}` or `{:deny, answer}`.

  A publication (`tool: "publish_artifact"`) is the other request whose answer carries
  more than a word, with what the gate shows under `publication`: the title, the kind, the
  files' count, the `visibility`, `teams` and `owner` the model proposed (`nil` where it
  proposed none; `teams` may be those the plane ticks by default), and for a new version
  `access`, who reads it now in words. Whom a new artifact is for is the person's to say:
  the answer takes `visibility` (`private` or `organisation`) and `teams` (names, their
  shape alone, since who may give it to a team is the plane's to refuse), together the
  whole audience, and `owner` (`me` or `team`). A new version keeps who reads it and whose
  it is, so all three are dropped on a republish. An `allow` that names no audience where
  nothing was proposed is refused, in a sentence, with the request still waiting. `allow_session` on one of those is this call's `allow`: a standing
  permission to publish for an audience not yet chosen would be nobody's choice. The
  decision names the `visibility`, `teams` and `owner` the call ran with and which of them the
  person `edited`, and the caller hears `{:allow, answer}` with them, to run the call as
  the person aimed it.

  Every answer is checked synchronously against its request, so a wrong one, a bare word
  among them, is refused to whoever sent it rather than dropped.
  """

  use GenServer

  alias Troupe.Session.Log
  alias Troupe.Tools.Delegate

  @enforce_keys [:session_id]
  defstruct [
    :session_id,
    mode: :wait,
    auto_approve: false,
    # A platform switch: with it on, a session may not grant itself a standing
    # permission. Every call goes back to the rule the definition carries, which is the
    # platform's, which is the point.
    managed_rules_only: false,
    pending: %{},
    resolved: %{},
    # Decisions read back from the log at start-up. A session that went dormant with an
    # approval answered but its tool not yet finished comes back, re-dispatches the call,
    # and must not ask the same person the same question again.
    decided: %{},
    # Requests read back from the log with no decision and no result yet: the calls a
    # session that slept mid-approval re-dispatches when it comes back.
    awaiting: %{},
    session_allows: MapSet.new()
  ]

  @type decision :: :allow | :deny | :allow_session | :allow_always

  @typedoc """
  What an answer carries besides its word, string-keyed as the protocol sends it: a
  delegation's `agent`, `brief` and `reason`, a publication's `visibility`, `owner` and
  `reason`, each only where given.
  """
  @type answer :: %{optional(String.t()) => term()}

  # -- client -----------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    GenServer.start_link(__MODULE__, opts, name: Troupe.Registry.approvals(session_id))
  end

  @doc """
  Ask for permission, blocking until someone decides.

  `:infinity` is deliberate: a human may take a minute, and the timeout that matters
  is the tool's own, enforced by the agent killing the task. `{:deny, :unattended}` is
  the answer of a session running in `:deny` mode, told apart from a person's no so
  the model hears why.
  """
  @spec request(String.t(), map()) ::
          :allow | :deny | {:deny, :unattended} | {:allow, answer()} | {:deny, answer()}
  def request(session_id, %{call_id: _, tool: _} = req) do
    GenServer.call(Troupe.Registry.approvals(session_id), {:request, req}, :infinity)
  catch
    # The gate restarting is not a reason to crash the tool task; it is a denial the
    # model can read and work around.
    :exit, _ -> if answered?(req), do: {:deny, %{}}, else: :deny
  end

  @doc """
  Answer an outstanding request. First response wins.

  `answer` is what a delegation's or a publication's answer carries besides its word. It
  is checked against the request before anything is decided, and a wrong one is answered
  `{:error, sentence}` with the request still waiting: an agent that is not one of the
  subagents offered, a brief missing a part, a publication allowed for nobody in
  particular, any of them on a request that is not that kind. A plain word is checked the
  same way, since a bare `allow` to a publication nobody has aimed is the wrong answer too.
  """
  @spec decide(
          String.t(),
          String.t(),
          decision(),
          Troupe.Protocol.Event.Actor.t() | nil,
          answer()
        ) ::
          :ok | {:error, String.t()}
  def decide(session_id, call_id, decision, actor \\ nil, answer \\ %{}) do
    GenServer.call(
      Troupe.Registry.approvals(session_id),
      {:decide, call_id, decision, actor, answer}
    )
  end

  @doc "Approve everything from now on, as `--auto-approve` does."
  @spec set_auto_approve(String.t(), boolean()) :: :ok
  def set_auto_approve(session_id, value) when is_boolean(value) do
    GenServer.call(Troupe.Registry.approvals(session_id), {:auto_approve, value})
  end

  @doc """
  Whether every request is answered yes on the spot, as `--auto-approve` asks: then
  nothing asks before a tool runs, which is what a workspace's command asks about first
  (Decision 814).
  """
  @spec auto_approve?(String.t()) :: boolean()
  def auto_approve?(session_id),
    do: GenServer.call(Troupe.Registry.approvals(session_id), :auto_approve?)

  @doc "Requests waiting for a decision, for the UI to render."
  @spec pending(String.t()) :: [map()]
  def pending(session_id), do: GenServer.call(Troupe.Registry.approvals(session_id), :pending)

  @doc """
  Whether the request waiting under `call_id` (asked by a call now, or read back from the
  log of a session that slept on it) may be answered with a lasting rule, `allow_always`:
  `{:ok, request}`, for the rule to be written before the answer; `{:error, :none}` where
  nothing waits; `{:error, {:managed, sentence}}` where the platform allows only its own
  rules; else `{:error, sentence}`. A delegation's or a publication's answer is about this
  one call's agent or audience, and a call that must be asked (a rule's `ask`, a tool that
  always asks) is not loosened by an `allow` of the person's, since the strictest rule
  holds: writing one would be a rule that changed nothing.
  """
  @spec lasting(String.t(), String.t()) ::
          {:ok, map()} | {:error, :none | {:managed, String.t()} | String.t()}
  def lasting(session_id, call_id),
    do: GenServer.call(Troupe.Registry.approvals(session_id), {:lasting, call_id})

  @managed_only "this platform allows only its own permission rules " <>
                  "(managed_permission_rules_only), so a rule of yours would not apply; allow it once"

  defp lasting(%{delegation: _}),
    do: {:error, "a delegation is allowed once or for its agent for the session, not always"}

  defp lasting(%{publication: _}),
    do: {:error, "a publication is aimed at its audience each time, so it is not allowed always"}

  defp lasting(%{rule: %{"rule" => rule}}) when is_binary(rule),
    do:
      {:error,
       "this call asks by the rule ask #{rule}, which an allow of yours does not loosen; " <>
         "allow it once"}

  defp lasting(%{always: true, tool: tool}),
    do: {:error, "#{tool} asks a person every time, whatever is allowed; allow it once"}

  # One rule cannot say both that the tool runs and that it may write its answer.
  defp lasting(%{save: %{"asks" => asks}, tool: tool}) do
    if "write_file" in asks,
      do:
        {:error,
         "this call also writes a file, which a rule for #{tool} does not allow; " <>
           "allow it once or for this session"},
      else: :ok
  end

  defp lasting(_req), do: :ok

  # -- server -----------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    Process.set_label("troupe approvals #{session_id}")

    state = %__MODULE__{
      session_id: session_id,
      mode: Keyword.get(opts, :mode, :wait),
      auto_approve: Keyword.get(opts, :auto_approve, false) == true,
      managed_rules_only: Keyword.get(opts, :managed_rules_only, false)
    }

    # Approvals are durable events precisely so they survive dormancy, and a gate that
    # forgot them on the way back would be the half of that promise nobody kept.
    {:ok, replay(state)}
  end

  defp replay(state) do
    state.session_id
    |> Log.replay()
    |> Enum.reduce(state, &fold/2)
  rescue
    # A session with no log yet — the very first start — has nothing to replay.
    _exception -> state
  catch
    :exit, _reason -> state
  end

  defp fold(%{type: "approval_requested", data: data} = event, state) do
    req =
      %{
        call_id: data["call_id"],
        tool: data["tool"],
        args: data["args"],
        agent_path: data["agent_path"] || event.agent
      }
      |> put_delegation(data["delegation"])
      |> put_publication(data["publication"])
      |> put_rule(data["rule"])
      |> put_save(data["save"])

    %{state | awaiting: Map.put(state.awaiting, req.call_id, req)}
  end

  defp fold(%{type: "approval_decided", data: data} = event, state) do
    decision = data["decision"]

    state = %{
      state
      | decided: Map.put(state.decided, data["call_id"], decided_answer(data)),
        awaiting: Map.delete(state.awaiting, data["call_id"]),
        resolved:
          Map.put(state.resolved, data["call_id"], %{
            agent_path: event.agent || data["agent_path"],
            by: describe_actor(event.actor)
          })
    }

    if decision in ["allow_session", "allow_always"] do
      %{state | session_allows: allow(state.session_allows, data)}
    else
      state
    end
  end

  # A call closed off some other way — timed out, interrupted — is waiting for nobody,
  # whatever its approval says.
  defp fold(%{type: "tool_call_completed", data: %{"call_id" => id}}, state),
    do: %{state | awaiting: Map.delete(state.awaiting, id)}

  defp fold(_event, state), do: state

  defp answer_for("deny"), do: :deny
  defp answer_for(_decision), do: :allow

  # A delegation decided before this tree started is handed back with what its answer
  # carried, read off the decision as it was written: the agent it went to, the brief as
  # edited, the word back.
  defp decided_answer(%{"tool" => "delegate"} = data) do
    {answer_for(data["decision"]), Map.take(data, ~w(agent brief reason edited))}
  end

  # A publication's likewise: whom it is for and whose it is, as the person aimed it.
  defp decided_answer(%{"tool" => "publish_artifact"} = data) do
    {answer_for(data["decision"]), Map.take(data, ~w(visibility teams owner edited))}
  end

  defp decided_answer(data), do: answer_for(data["decision"])

  defp allow(standing, data), do: Enum.reduce(allow_keys(data), standing, &MapSet.put(&2, &1))

  # What `allow_session` lets through from then on: a tool, or for a delegation the agent
  # it went to, so `always` for `general` is not `always` for every agent. A call that
  # writes its answer to a file and needed the yes for that lets this tool save its
  # answers, and stands for no other write: `write_file` itself is never among them.
  defp allow_keys(%{"tool" => "delegate"} = data),
    do: [{"delegate", data["agent"] || get_in(data, ["args", "agent"])}]

  defp allow_keys(%{"tool" => tool, "save" => %{"asks" => asks}} = data) when is_list(asks) do
    if "write_file" in asks,
      do: [{:save, tool} | List.delete(asks, "write_file")],
      else: [data["tool"]]
  end

  defp allow_keys(data), do: [data["tool"]]

  defp put_save(req, save) when is_map(save), do: Map.put(req, :save, save)
  defp put_save(req, _none), do: req

  # Whether a standing answer of the session covers this request.
  defp standing?(standing, %{save: %{"asks" => asks}, tool: tool} = req) do
    if "write_file" in asks,
      do: MapSet.member?(standing, {:save, tool}) or Enum.all?(asks, &MapSet.member?(standing, &1)),
      else: MapSet.member?(standing, request_key(req))
  end

  defp standing?(standing, req), do: MapSet.member?(standing, request_key(req))

  defp put_delegation(req, delegation) when is_map(delegation),
    do: Map.put(req, :delegation, delegation)

  defp put_delegation(req, _none), do: req

  defp put_publication(req, publication) when is_map(publication),
    do: Map.put(req, :publication, publication)

  defp put_publication(req, _none), do: req

  defp put_rule(req, rule) when is_map(rule), do: Map.put(req, :rule, rule)
  defp put_rule(req, _none), do: req

  defp managed(decision) when decision in [:allow_session, :allow_always], do: :allow
  defp managed(decision), do: decision

  @impl GenServer
  def handle_call({:request, req}, from, state) do
    cond do
      state.auto_approve == true and not always?(req) and not delegation?(req) ->
        {:reply, reply(req, :allow, %{}), state}

      standing?(state.session_allows, req) and not always?(req) ->
        {:reply, reply(req, :allow, %{}), state}

      # Already answered, and the tool is only asking again because the session came back
      # and re-dispatched it. Asking a second time would be a question the person has
      # already answered.
      Map.has_key?(state.decided, req.call_id) ->
        {:reply, Map.fetch!(state.decided, req.call_id), state}

      # Nobody to ask. Both events are written all the same — the request so the
      # transcript shows what the agent wanted, the decision so a later activation
      # finds the call answered rather than pending — and the actor is the system,
      # because no person made this choice.
      state.mode == :deny ->
        Log.append(state.session_id, req.agent_path, :approval_requested, requested(req))

        Log.append(
          state.session_id,
          req.agent_path,
          :approval_decided,
          Map.put(describe(req), "decision", "deny")
        )

        resolved = Map.put(state.resolved, req.call_id, resolved_by(req, nil))
        decided = Map.put(state.decided, req.call_id, reply(req, :deny, %{}))
        {:reply, {:deny, :unattended}, %{state | resolved: resolved, decided: decided}}

      true ->
        {caller, _tag} = from
        monitor = Process.monitor(caller)

        pending = Map.put(state.pending, req.call_id, %{from: from, monitor: monitor, req: req})

        # Durable, not ephemeral: an approval outlives dormancy and may be answered
        # days later, so it has to be in the log rather than only on the wire.
        Log.append(state.session_id, req.agent_path, :approval_requested, requested(req))

        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_call({:auto_approve, value}, _from, state) do
    # Turning auto-approve on releases everyone already waiting: the user just said
    # yes to everything, and leaving them blocked would be a surprising deadlock.
    state = if value, do: release_all(state), else: state
    {:reply, :ok, %{state | auto_approve: value}}
  end

  def handle_call(:pending, _from, state) do
    {:reply, Enum.map(state.pending, fn {_id, entry} -> entry.req end), state}
  end

  def handle_call(:auto_approve?, _from, state), do: {:reply, state.auto_approve, state}

  def handle_call({:lasting, call_id}, _from, state) do
    answer =
      case asked(state, call_id) do
        nil ->
          {:error, :none}

        _req when state.managed_rules_only ->
          {:error, {:managed, @managed_only}}

        req ->
          with :ok <- lasting(req), do: {:ok, req}
      end

    {:reply, answer, state}
  end

  # A lasting rule the daemon has written for the person (`always`: the rule, its scope and
  # its file, which the decision carries): checked as a plain `allow` besides, and refused
  # where `lasting/1` says a rule would change nothing.
  def handle_call({:decide, call_id, :allow_always, actor, answer}, _from, state) do
    {always, answer} = Map.pop(answer, "always")

    case asked(state, call_id) do
      nil ->
        {:reply, :ok, already_resolved(state, call_id)}

      _req when state.managed_rules_only ->
        {:reply, {:error, @managed_only}, state}

      req ->
        case kept_always(req, answer, always) do
          {:ok, answer} -> {:reply, :ok, answer_request(state, call_id, :allow_always, actor, answer)}
          {:error, sentence} -> {:reply, {:error, sentence}, state}
        end
    end
  end

  # Every answer is checked against the request first, and a wrong one leaves the request
  # waiting for a right one.
  def handle_call({:decide, call_id, decision, actor, answer}, _from, state) do
    case asked(state, call_id) do
      nil ->
        {:reply, :ok, already_resolved(state, call_id)}

      req ->
        case check_answer(req, decision, answer) do
          {:ok, answer} ->
            {:reply, :ok,
             answer_request(state, call_id, for_this_call(req, decision), actor, answer)}

          {:error, sentence} ->
            {:reply, {:error, sentence}, state}
        end
    end
  end

  # A lasting rule's answer: one a rule can be for, checked as a plain allow, carrying the rule.
  defp kept_always(req, answer, always) do
    with :ok <- lasting(req),
         {:ok, answer} <- check_answer(req, :allow, answer) do
      {:ok, if(is_map(always), do: Map.put(answer, "always", always), else: answer)}
    end
  end

  # A new publication the model aimed at nobody takes no standing permission: the person
  # chose an audience for this call, and "always" would let the next call publish for one
  # not yet chosen. It is this call's allow. A new version's readers are kept, so its
  # standing allow is the tool's as any call's.
  defp for_this_call(%{publication: %{"visibility" => nil, "id" => nil}}, :allow_session), do: :allow
  defp for_this_call(_req, decision), do: decision

  defp answer_request(state, call_id, decision, actor, answer) do
    case Map.pop(state.pending, call_id) do
      {nil, _} ->
        not_pending(state, call_id, decision, actor, answer)

      {entry, pending} ->
        Process.demonitor(entry.monitor, [:flush])
        GenServer.reply(entry.from, reply(entry.req, decision, answer))
        record(%{state | pending: pending}, entry.req, decision, actor, answer)
    end
  end

  defp asked(state, call_id) do
    case Map.fetch(state.pending, call_id) do
      {:ok, entry} -> entry.req
      :error -> Map.get(state.awaiting, call_id)
    end
  end

  # Asked before this tree started, and not yet asked again. Answering a dormant session's
  # approval is what wakes it, so the answer can arrive before the call it answers has
  # gone back out; it is kept, and handed over when that call asks.
  defp not_pending(state, call_id, decision, actor, answer) do
    case Map.fetch(state.awaiting, call_id) do
      {:ok, req} -> record(state, req, decision, actor, answer)
      :error -> already_resolved(state, call_id)
    end
  end

  defp record(state, req, decision, actor, answer) do
    # `allow_session` becomes a plain `allow` where the platform holds the rules: the
    # call in front of the person is answered, and nothing standing is created. The
    # *decision that was made* still goes in the log as `allow`, because an event
    # saying `allow_session` beside a session that allows nothing would be a log that
    # disagreed with itself.
    decision = if state.managed_rules_only, do: managed(decision), else: decision
    data = req |> describe() |> Map.put("decision", Atom.to_string(decision)) |> Map.merge(answer)

    # A lasting rule is written into a file the session read as it started, so for the rest
    # of this session the tool is allowed here as `allow_session` allows it; a session
    # started later reads the rule.
    allows =
      if decision in [:allow_session, :allow_always],
        do: allow(state.session_allows, data),
        else: state.session_allows

    Log.append(state.session_id, req.agent_path, :approval_decided, data, actor)

    %{
      state
      | resolved: Map.put(state.resolved, req.call_id, resolved_by(req, actor)),
        decided: Map.put(state.decided, req.call_id, reply(req, decision, answer)),
        awaiting: Map.delete(state.awaiting, req.call_id),
        session_allows: allows
    }
  end

  # -- a delegation's and a publication's answers ----------------------------------

  defp delegation?(req), do: Map.has_key?(req, :delegation)
  defp publication?(req), do: Map.has_key?(req, :publication)

  # A request whose answer carries more than its word, and whose caller hears it.
  defp answered?(req), do: delegation?(req) or publication?(req)

  defp request_key(%{delegation: %{"agent" => agent}}), do: {"delegate", agent}
  defp request_key(req), do: req.tool

  # What the caller waiting on a request hears.
  defp reply(req, decision, answer) do
    word = if decision == :deny, do: :deny, else: :allow
    if answered?(req), do: {word, answer}, else: word
  end

  # A plain answer to a plain request; for a delegation, what the answer carries, held to
  # the request: an agent among the subagents it offered, a brief of the same shape, a
  # word back only with a no. What is written is what runs: an allowing answer always
  # names its agent, and names its brief when the person changed it.
  defp check_answer(%{delegation: delegation}, decision, answer) do
    with :ok <- known_keys(answer),
         {:ok, agent} <- check_agent(delegation, decision, answer["agent"]),
         {:ok, brief} <- check_brief(delegation, decision, answer["brief"]),
         {:ok, reason} <- check_reason(decision, answer["reason"]) do
      {:ok,
       %{"agent" => agent, "brief" => brief, "reason" => reason}
       |> Map.reject(fn {_key, value} -> is_nil(value) end)
       |> with_edited(delegation["brief"])}
    end
  end

  # A publication's: whom it is for, in one of the four shapes (whether the person is in
  # the team is the plane's to refuse, at publish), whose it is, and a word back only with
  # a no. An allow must name an audience, the model's where it proposed one and the person
  # said nothing, and is refused where neither did: an artifact is published for somebody.
  defp check_answer(%{publication: publication}, decision, answer) do
    with :ok <- publication_keys(answer),
         {:ok, visibility, teams} <- check_audience(publication, decision, answer["visibility"], answer["teams"]),
         {:ok, owner} <- check_owner(publication, decision, answer["owner"]),
         {:ok, reason} <- check_reason(decision, answer["reason"]) do
      {:ok,
       %{"visibility" => visibility, "teams" => teams, "owner" => owner, "reason" => reason}
       |> Map.reject(fn {_key, value} -> is_nil(value) end)
       |> with_aimed(publication, decision)}
    end
  end

  defp check_answer(_req, _decision, answer) when map_size(answer) == 0, do: {:ok, %{}}

  defp check_answer(req, _decision, answer) do
    if Map.keys(answer) -- ~w(visibility teams owner reason) == [],
      do:
        {:error,
         "visibility, teams, owner and reason answer a publication, and this asks about #{req.tool}"},
      else:
        {:error, "agent, brief and reason answer a delegation, and this asks about #{req.tool}"}
  end

  defp publication_keys(answer) do
    case Map.keys(answer) -- ~w(visibility teams owner reason) do
      [] ->
        :ok

      keys ->
        {:error,
         "a publication's answer takes visibility, teams, owner and reason, not #{Enum.join(keys, ", ")}"}
    end
  end

  @audiences "visibility is private or organisation, and teams the names of the teams that read it"

  # Whom a new one is for: the answer's audience where it names one, whole (no teams
  # answered is none), else the proposal, the model's or the teams the plane ticked. A
  # new version keeps who reads it, so an audience answered for one is dropped rather than
  # sent for the plane to refuse. `team:<name>`, the shape of before, is that one team.
  defp check_audience(_publication, :deny, _visibility, _teams), do: {:ok, nil, nil}
  defp check_audience(%{"id" => id}, _decision, _visibility, _teams) when is_binary(id), do: {:ok, nil, nil}

  defp check_audience(publication, _decision, nil, nil) do
    case {publication["visibility"], publication["teams"]} do
      {nil, teams} when teams in [nil, []] -> {:error, "say whom it is for: #{@audiences}"}
      {visibility, teams} -> {:ok, visibility, teams}
    end
  end

  defp check_audience(publication, decision, "team:" <> name, teams) when name != "",
    do: check_audience(publication, decision, "private", Enum.uniq(List.wrap(teams) ++ [name]))

  defp check_audience(_publication, _decision, visibility, teams) do
    cond do
      visibility not in [nil, "private", "organisation"] ->
        {:error, "#{@audiences}, not visibility #{inspect(visibility)}"}

      not (is_nil(teams) or (is_list(teams) and Enum.all?(teams, &(is_binary(&1) and &1 != "")))) ->
        {:error, "#{@audiences}, not teams #{inspect(teams)}"}

      true ->
        {:ok, visibility || "private", teams}
    end
  end

  defp check_owner(_publication, :deny, _owner), do: {:ok, nil}

  # Whose an artifact is does not change with a version, so a republish takes no owner:
  # one given is dropped rather than sent for the plane to refuse.
  defp check_owner(%{"id" => id}, _decision, _owner) when is_binary(id), do: {:ok, nil}
  defp check_owner(publication, _decision, nil), do: {:ok, publication["owner"]}
  defp check_owner(_publication, _decision, owner) when owner in ~w(me team), do: {:ok, owner}

  defp check_owner(_publication, _decision, other),
    do: {:error, "owner is me or team, not #{inspect(other)}"}

  # Which of the audience and the owner the person changed from the model's proposal, an
  # audience chosen where the model proposed none among them: what the tool says it ran as.
  defp with_aimed(answer, _publication, :deny), do: answer

  defp with_aimed(answer, publication, _decision) do
    edited =
      for key <- ~w(visibility teams owner),
          Map.has_key?(answer, key),
          answer[key] != publication[key],
          do: key

    Map.put(answer, "edited", edited)
  end

  defp known_keys(answer) do
    case Map.keys(answer) -- ~w(agent brief reason) do
      [] ->
        :ok

      keys ->
        {:error,
         "a delegation's answer takes agent, brief and reason, not #{Enum.join(keys, ", ")}"}
    end
  end

  defp check_agent(_delegation, :deny, _agent), do: {:ok, nil}
  defp check_agent(delegation, _decision, nil), do: {:ok, delegation["agent"]}

  defp check_agent(delegation, _decision, agent) when is_binary(agent) do
    offered = for %{"name" => name} <- List.wrap(delegation["agents"]), do: name

    if agent in offered,
      do: {:ok, agent},
      else: {:error, "#{agent} is not a subagent this can go to: #{Enum.join(offered, ", ")}"}
  end

  defp check_agent(_delegation, _decision, other),
    do: {:error, "agent is a subagent's name, not #{inspect(other)}"}

  defp check_brief(_delegation, :deny, _brief), do: {:ok, nil}
  defp check_brief(_delegation, _decision, nil), do: {:ok, nil}

  defp check_brief(delegation, _decision, edits) do
    before = delegation["brief"] || %{}

    case Delegate.edit(before, edits) do
      {:ok, ^before} -> {:ok, nil}
      {:ok, brief} -> {:ok, brief}
      {:error, sentence} -> {:error, sentence}
    end
  end

  defp check_reason(:deny, reason) when is_binary(reason) do
    case String.trim(reason) do
      "" -> {:ok, nil}
      text -> {:ok, text}
    end
  end

  defp check_reason(_decision, nil), do: {:ok, nil}
  defp check_reason(:deny, other), do: {:error, "reason is a word back, not #{inspect(other)}"}
  defp check_reason(_decision, _reason), do: {:error, "a word back goes with a denial"}

  defp with_edited(%{"brief" => brief} = answer, before),
    do: Map.put(answer, "edited", Delegate.edited(before || %{}, brief))

  defp with_edited(answer, _before), do: answer

  # A second answer to a decided prompt is not an error — two people watching one
  # session is the normal case — so it is reported as an event and changes nothing.
  defp already_resolved(state, call_id) do
    case Map.fetch(state.resolved, call_id) do
      {:ok, %{agent_path: agent_path, by: by}} ->
        Log.append(state.session_id, agent_path, :approval_resolved, %{
          "call_id" => call_id,
          "resolved_by" => by
        })

        state

      :error ->
        state
    end
  end

  defp resolved_by(req, actor) do
    %{agent_path: req.agent_path, by: describe_actor(actor)}
  end

  defp describe_actor(nil), do: "system"
  defp describe_actor(%{display_name: name}) when is_binary(name) and name != "", do: name
  defp describe_actor(%{subject: subject}) when is_binary(subject), do: subject
  defp describe_actor(_actor), do: "system"

  @impl GenServer
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    {gone, pending} =
      Enum.split_with(state.pending, fn {_id, entry} -> entry.monitor == monitor end)

    # The call that was asking has been closed off — timed out, cancelled — so nothing is
    # waiting for this answer any more, including a call from before the tree started.
    awaiting = Map.drop(state.awaiting, Enum.map(gone, &elem(&1, 0)))

    {:noreply, %{state | pending: Map.new(pending), awaiting: awaiting}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The log is JSON, so the request crosses into it as plain data.
  defp describe(req) do
    data = %{
      "call_id" => req.call_id,
      "tool" => req.tool,
      "args" => req.args,
      "agent_path" => req.agent_path
    }

    case req do
      %{save: save} -> Map.put(data, "save", save)
      _none -> data
    end
  end

  # The request as it is asked: a delegation's with what the gate shows, a publication's
  # with what the person aims, and one a per-tool rule asks with that rule (#658), so the
  # person sees why it asks; each with the folder the call acts in where the tool said it,
  # so a person answering from another device sees it as one at the laptop does.
  defp requested(%{cwd: cwd} = req) when is_binary(cwd),
    do: req |> asked() |> Map.put("cwd", cwd)

  defp requested(req), do: asked(req)

  defp asked(%{delegation: delegation} = req),
    do: Map.put(describe(req), "delegation", delegation)

  defp asked(%{publication: publication} = req),
    do: req |> requested_rule() |> Map.put("publication", publication)

  defp asked(req), do: requested_rule(req)

  defp requested_rule(%{rule: rule} = req) when is_map(rule),
    do: Map.put(describe(req), "rule", rule)

  defp requested_rule(req), do: describe(req)

  # A request that must be asked (`always: true`), and a delegation a person asked to see,
  # stay for their answers.
  defp release_all(state) do
    {kept, released} =
      Enum.split_with(state.pending, fn {_id, entry} ->
        always?(entry.req) or delegation?(entry.req)
      end)

    Enum.each(released, fn {_id, entry} ->
      Process.demonitor(entry.monitor, [:flush])
      GenServer.reply(entry.from, reply(entry.req, :allow, %{}))
    end)

    %{state | pending: Map.new(kept)}
  end

  # A call the tool says must be asked about (Decision 823): neither `auto_approve` nor a
  # standing `allow_session` answers it, only a person, or `mode: :deny`'s no.
  defp always?(req), do: Map.get(req, :always, false) == true
end
