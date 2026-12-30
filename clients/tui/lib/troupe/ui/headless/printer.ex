defmodule Troupe.UI.Headless.Printer do
  @moduledoc """
  Headless renderer: prints the event stream as plain lines prefixed by
  `agent_path`, for CI and scripting. Notifies `:on_rest` once, with an exit code,
  when the target branch rests. Pending approvals are denied (use `--auto-approve`).
  When a turn ends, what it cost is one line, the window's (`Model.turn_line/1`).

  The target rests when its turn ends (`turn_ended`), when the turn is cancelled, or
  when it is done (`agent_done`). All three are read from the log, never from the live
  `agent_state`, which may be dropped under load and says `idle` once before the task is
  even taken. A model that answers in prose and never calls `finish` ends its turn like
  any other, and that is a rest.

  A rest with a line still queued is not the end of the run. Another client attached to
  the session can send a line while the target works; it is written as `input_queued`,
  and the target takes it as its next turn the moment this one ends. So the run waits for
  that turn and prints its reply, and ends at the first rest with nothing queued. A target
  that ended short takes no more input and ends the run as it is, and a queued line that is
  not taken within `:queued_ms` (a minute) ends it too, rather than leaving a script
  waiting on a turn that is not coming.

  The code says how the run ended:

    * `0` — the turn ended, or the agent finished
    * `1` — the agent ended short (budget, refusal, a cut or empty reply, a tool that kept
      failing), its last model request failed, the turn was cancelled or stopped because
      a tool kept failing, or the agent kept crashing and its session stopped (Decision
      727; the last line says what it raised)
    * `3` — it asked for something only a person can allow, and nobody was there: an
      approval was refused (Decision 20)

  `2` is the CLI's own, for a command line it cannot parse.

  The session is the daemon's, and the connection to it can go: a daemon that is stopped
  or crashes. The client reconnects on its own, and a daemon that comes back within a
  minute (`:reconnect_ms`) costs a script nothing; one that does not is a run that ended
  short, `1`, rather than a script waiting for ever on a rest that cannot come.

  A prompt that draws nothing is said once, after `:stall_ms` (45 s): the daemon took
  the line and has sent no model request, or the request went out and nothing has come
  back from the model's host. One line each, never repeated, with what to run and where
  the daemon's log is; the same thresholds and facts as the window's box, since a script's
  log is read by the same person at the same 11pm. The clock starts again at the request,
  and stops at the first byte (a delta, a reply, a model error) or the turn's end.

  A session starts working the moment it is created, and this process is started
  after that, so a quick run can have finished — and rested — before anything here
  subscribes. So what the session has already done is read back from its journal
  and handled exactly like the live stream, and a durable event that arrives both
  ways (one published while the journal was being read) is handled once.
  """

  use GenServer

  alias Troupe.Client
  alias Troupe.Client.Message
  alias Troupe.Protocol.Words
  alias Troupe.UI.{ModelError, ProfileView}
  alias Troupe.UI.TUI.Model

  @reconnect_ms 60_000
  @queued_ms 60_000
  @stall_ms 45_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name))

  @doc """
  The profiles the person may use as plain lines, `troupe profiles`'s: each name and its
  summary, the words the terminal's `/profiles` uses (`Troupe.UI.ProfileView`).
  """
  @spec profiles_lines([map()]) :: [String.t()]
  def profiles_lines(pages), do: pages |> ProfileView.list_lines() |> ProfileView.plain()

  @doc """
  One profile's page as plain lines, `troupe profiles <name>`'s: its name, the sentence
  its bundle's author wrote right under it where there is one, then the six groups the
  terminal's frame shows, in the same words.
  """
  @spec profile_lines(map(), pos_integer()) :: [String.t()]
  def profile_lines(page, width \\ 80) do
    gap = if ProfileView.about(page), do: [], else: [""]

    ["profile " <> ProfileView.name(page)] ++
      gap ++ ProfileView.plain(ProfileView.lines(page, width))
  end

  @impl true
  def init(opts) do
    sid = Keyword.fetch!(opts, :session_id)
    :ok = Client.subscribe(sid)
    io = Keyword.get(opts, :io, :stdio)

    case Client.watch_status(sid) do
      %{enabled: true, backend: backend} ->
        IO.puts(io, "watcher> watch mode on (backend: #{backend})")

      _ ->
        :ok
    end

    state = %{
      session_id: sid,
      target: Keyword.get(opts, :target),
      on_rest: Keyword.get(opts, :on_rest),
      io: io,
      streaming: %{},
      seen: MapSet.new(),
      # The lines printed for inputs the agent has not yet taken, by command id.
      printed_inputs: %{},
      # What the exit code needs to know by the time the target rests.
      failed: false,
      refused: MapSet.new(),
      # The refused that were delegations a person asked to see first (root Decision 850),
      # which `--auto-approve` does not answer, so the last line does not suggest it.
      gated: MapSet.new(),
      # The refused that a per-tool permission rule asked about (root #658), which
      # `--auto-approve` does not answer either.
      ruled: MapSet.new(),
      # Budget questions by id, `:said` once the line is printed and `:stopped` once
      # answered no: the item is drawn again once the question that rides beside it
      # arrives with its options (Decision 120), and it is that question which is
      # answered, once.
      budgets: %{},
      rested: false,
      # Lines sent to the target while it worked and not yet taken, by command id.
      queued: MapSet.new(),
      # Set while a rest waits on them: the timer that ends the run if they are not taken,
      # and how the run ended as that rest said it.
      held: nil,
      reconnect_ms: Keyword.get(opts, :reconnect_ms, @reconnect_ms),
      queued_ms: Keyword.get(opts, :queued_ms, @queued_ms),
      # `troupe resume --headless` (root Decision 812): an event stamped before this (ms) is
      # the session's history, neither printed nor read as this run's rest.
      since: Keyword.get(opts, :since),
      # And a durable event at or below this `seq`, whenever it reaches this process: the
      # last turn's end can be stamped after `since` by the time it is read here.
      after_seq: Keyword.get(opts, :after_seq),
      # Set while the connection is down: the timer that ends the run if it stays down.
      lost: nil,
      # Set while a prompt or a request has drawn nothing yet: the timer that says so
      # (see the moduledoc), and what the target was last heard doing.
      stall: nil,
      stall_ms: Keyword.get(opts, :stall_ms, @stall_ms),
      doing: nil,
      host: Keyword.get_lazy(opts, :host, fn -> host(sid) end)
    }

    # Subscribed first, read back second: anything published in between is in both,
    # and `seen` drops the second copy, where the other order would lose it. A connection
    # already down by now said so before anything here listened.
    state = Enum.reduce(Client.events(sid), state, &handle_event/2)
    {:ok, connection(state, Client.capability(sid).up?)}
  end

  @impl true
  def handle_info({:troupe_event, event}, state), do: {:noreply, handle_event(event, state)}

  def handle_info({:connection_lost, ref}, %{lost: ref} = state) do
    why =
      "lost the connection to the daemon, and it did not come back within #{Words.duration(state.reconnect_ms)}"

    {:noreply, rest(state, {1, why})}
  end

  def handle_info({:queued_lost, ref}, %{held: {ref, outcome}, rested: false} = state) do
    say(
      state,
      state.target,
      "a line sent while the agent worked was not taken within #{Words.duration(state.queued_ms)}"
    )

    {:noreply, rest(state, outcome)}
  end

  def handle_info({:stalled, ref, on}, %{stall: {ref, on}} = state) do
    log = Model.daemon_log()
    next = "`troupe doctor` asks the model for a token, and the daemon's log is #{log}"

    case on do
      :request ->
        say(
          state,
          state.target,
          "nothing has happened for #{Words.duration(state.stall_ms)}: the daemon took the prompt and has not sent " <>
            "the model request; #{next}"
        )

      :answer ->
        say(
          state,
          state.target,
          "no answer from #{state.host} for #{Words.duration(state.stall_ms)} after the request; #{next}"
        )
    end
    |> then(&{:noreply, %{&1 | stall: nil}})
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Where the session's model calls go, for the line that says nothing came back from it.
  defp host(sid) do
    case Client.context(sid) do
      {_workspace, config} -> Model.host_of(config) || "the model"
      _ -> "the model"
    end
  end

  # The client says when the session's connection goes down and comes back up; a timer
  # runs while it is down.
  defp connection(%{lost: nil} = state, false) do
    ref = make_ref()
    Process.send_after(self(), {:connection_lost, ref}, state.reconnect_ms)
    %{state | lost: ref}
  end

  defp connection(state, true), do: %{state | lost: nil}
  defp connection(state, _up?), do: state

  # Said once an outage, when it starts, so that a script's log shows why it is quiet.
  defp lost(%{lost: nil} = state, path, false),
    do:
      say(
        state,
        path,
        "lost the connection to the daemon; waiting #{Words.duration(state.reconnect_ms)} for it"
      )

  defp lost(state, _path, _up?), do: state

  defp handle_event(event, state) do
    case first_time(event, state) do
      {:ok, state} ->
        if history?(event, state),
          do: state,
          else: event |> print(state) |> then(&react(event, &1)) |> then(&stall(event, &1))

      :seen ->
        state
    end
  end

  # The target's prompt starts the clock on the daemon's model request; the request (the
  # `thinking` it arrives as, told once) starts it again on the first byte; a byte, or
  # the log's word that the turn is over, stops it. A copy of the prompt queued while the
  # agent worked, or drawn here as it was sent, is not the turn starting.
  defp stall(%{type: :input, agent_path: p, data: d}, %{target: p} = state) do
    if Map.get(d, :queued, false) or Map.get(d, :optimistic, false),
      do: state,
      else: arm(state, :request)
  end

  defp stall(%{type: :agent_state, agent_path: p, seq: seq, data: %{to: to}}, %{target: p} = state) do
    was = state.doing
    state = %{state | doing: to}

    cond do
      to == :thinking and was != :thinking -> arm(state, :answer)
      to in [:idle, :done] and is_integer(seq) -> disarm(state)
      true -> state
    end
  end

  defp stall(%{type: type, agent_path: p}, %{target: p} = state)
       when type in [:llm_delta, :assistant_message, :llm_error],
       do: disarm(state)

  defp stall(_event, state), do: state

  defp arm(state, on) do
    state = disarm(state)
    ref = make_ref()
    Process.send_after(self(), {:stalled, ref, on}, state.stall_ms)
    %{state | stall: {ref, on}}
  end

  defp disarm(state), do: %{state | stall: nil}

  # By its place in the log where it has one; by the stamp otherwise: what this client
  # wrote in the journal when it opened the session before carries no `seq`, and is
  # history all the same.
  defp history?(%{seq: seq}, %{after_seq: last}) when is_integer(seq) and is_integer(last),
    do: seq <= last

  defp history?(%{ts: ts}, %{since: since}) when is_integer(ts) and is_integer(since),
    do: ts < since

  defp history?(_event, _state), do: false

  # Durable events carry a sequence number, unique within their session's window; a
  # transient event has none and is never replayed anyway. One durable event can become
  # several local ones, all with its `seq` (`cancelled` is a note and a state), so the
  # type is part of the key, or only the first of them would ever be handled.
  defp first_time(%{seq: seq, agent_path: path, type: type}, state) when is_integer(seq),
    do: once({path, seq, type}, state)

  # A branch's window opening carries no `seq`, and comes both ways like a durable event
  # does; a window opens once, so it is handled once.
  defp first_time(%{type: :branch_spawned, agent_path: path}, state),
    do: once({path, :branch_spawned}, state)

  defp first_time(_event, state), do: {:ok, state}

  defp once(key, state) do
    if MapSet.member?(state.seen, key),
      do: :seen,
      else: {:ok, %{state | seen: MapSet.put(state.seen, key)}}
  end

  defp react(event, state) do
    case event do
      # The target at rest, as the log says it: `turn_ended` and `cancelled` arrive as a
      # durable `idle`, `agent_done` as a durable `done`. A live `agent_state` has no
      # `seq`, and is not a rest (see the moduledoc).
      %{type: :agent_state, agent_path: path, seq: seq, data: %{to: to} = data}
      when path == state.target and is_integer(seq) and to in [:idle, :done] ->
        if takes_more?(data) and MapSet.size(state.queued) > 0,
          do: hold(state, outcome(state, data)),
          else: rest(state, outcome(state, data))

      # A line sent to the target while it worked (see the moduledoc): queued, then taken
      # as the `user_input` that names the same send. A copy this VM drew as it sent it is
      # neither.
      %{type: :input, agent_path: path, data: %{command_id: id} = d}
      when path == state.target and is_binary(id) ->
        cond do
          Map.get(d, :optimistic, false) -> state
          Map.get(d, :queued, false) -> %{state | queued: MapSet.put(state.queued, id)}
          true -> taken(state, id)
        end

      %{type: :llm_error, agent_path: path} when path == state.target ->
        %{state | failed: true}

      # Counted when asked, not when answered: the request is in the log before the tool
      # waits on it, while the answer is written after the tool has it and can land behind
      # the rest it led to. Its subagents' requests count as its own, being for its task.
      %{type: :approval_requested, agent_path: path, data: %{call_id: id} = data} ->
        cond do
          not (path == state.target or String.starts_with?(path, state.target <> "/")) ->
            state

          is_map(data[:delegation]) ->
            %{state | refused: MapSet.put(state.refused, id), gated: MapSet.put(state.gated, id)}

          is_map(data[:rule]) ->
            %{state | refused: MapSet.put(state.refused, id), ruled: MapSet.put(state.ruled, id)}

          true ->
            %{state | refused: MapSet.put(state.refused, id)}
        end

      # Somebody else, attached to the same session, said yes before headless mode said no.
      %{type: :approval_answered, data: %{call_id: id, decision: decision}}
      when decision != :deny ->
        %{state | refused: MapSet.delete(state.refused, id)}

      # The session's connection, as the client sees it: down starts the clock on the run
      # (see the moduledoc), up stops it. Before the first event names the agent, the
      # client calls it `session`.
      %{type: :remote_status, agent_path: path, data: %{up?: up?}}
      when path == state.target or path == "session" ->
        state |> lost(path, up?) |> connection(up?)

      _ ->
        state
    end
  end

  # How the run ended, as an exit code and, when it is not 0, the reason in words.
  defp outcome(state, data) do
    cond do
      data.to == :done and data[:reason] not in [nil, "finished"] ->
        {1, "the agent ended #{data.reason}"}

      data[:reason] == "cancelled" ->
        {1, "the turn was cancelled"}

      data[:reason] == "tool_failures" ->
        {1, "a tool kept failing, and the harness stopped the turn"}

      data[:reason] == "agent_failed" ->
        {1, crashed(data[:detail])}

      state.failed ->
        {1, "the model request failed"}

      MapSet.size(state.refused) > 0 and MapSet.subset?(state.refused, state.gated) ->
        {3,
         refusals(MapSet.size(state.refused)) <>
           ", with nobody to ask: delegations that ask first (delegation.ask)"}

      MapSet.size(state.ruled) > 0 and
          MapSet.subset?(state.refused, MapSet.union(state.gated, state.ruled)) ->
        {3,
         refusals(MapSet.size(state.refused)) <>
           ", with nobody to ask: calls a permission rule asks about, which --auto-approve does not answer"}

      MapSet.size(state.refused) > 0 ->
        {3, refusals(MapSet.size(state.refused)) <> ", with nobody to ask (use --auto-approve)"}

      true ->
        {0, nil}
    end
  end

  defp refusals(1), do: "an approval was refused"
  defp refusals(n), do: "#{n} approvals were refused"

  # One line, as the window says it: the first line of what the agent raised.
  defp crashed(detail) when is_binary(detail) and detail != "",
    do: "the agent kept crashing, and its session stopped: " <> hd(String.split(detail, "\n"))

  defp crashed(_detail), do: "the agent kept crashing, and its session stopped"

  # A turn that ended, or was cancelled, leaves the target taking input, and so does a
  # finish: the next line wakes it. One that ended short drops what it is sent, and a
  # session whose agent kept crashing has stopped.
  defp takes_more?(%{to: :done} = data), do: data[:reason] in [nil, "finished"]
  defp takes_more?(%{reason: "agent_failed"}), do: false
  defp takes_more?(_data), do: true

  # The rest waits on the queued lines: until the target takes them, or for `:queued_ms`.
  defp hold(%{held: nil} = state, outcome) do
    ref = make_ref()
    Process.send_after(self(), {:queued_lost, ref}, state.queued_ms)
    %{state | held: {ref, outcome}}
  end

  defp hold(state, _outcome), do: state

  # Taken, the line is the turn the run now waits for, and its end is the rest that counts.
  defp taken(state, id) do
    queued = MapSet.delete(state.queued, id)
    held = if MapSet.size(queued) == 0, do: nil, else: state.held
    %{state | queued: queued, held: held}
  end

  # Once: the run ends at its first rest with nothing queued, and a later one (watch input
  # woke the agent again before the VM went) is not a second answer.
  defp rest(%{rested: true} = state, _outcome), do: state

  defp rest(state, {code, why}) do
    if why, do: line(state, state.target, "exit #{code}: #{why}")
    if state.on_rest, do: state.on_rest.(code)
    %{state | rested: true}
  end

  defp print(%{type: :llm_delta}, state), do: state

  defp print(%{type: :assistant_message, agent_path: p, data: d}, state) do
    text = Message.text(d.content)
    if text != "", do: line(state, p, text)

    for tu <- Message.tool_uses(d.content),
        do: line(state, p, "→ #{tu.name} #{Jason.encode!(tu.input)}")

    state
  end

  # One line per input, however many copies of it arrive, as the TUI draws it (Decision
  # 117). A line sent while the agent works is written as `input_queued` and then as the
  # `user_input` the agent takes it as, both naming the send's command id, and a line sent
  # from this VM is rendered as it goes as well. The first copy prints the line, and the
  # `user_input`, always the last, forgets the id. A copy that says something else prints
  # too: a task edit is queued as the edit and taken as the agent's note of it.
  defp print(%{type: :input, agent_path: p, data: %{command_id: id, content: text} = d}, state)
       when is_binary(id) do
    state = if state.printed_inputs[id] == text, do: state, else: say(state, p, "< #{text}")

    if Map.get(d, :optimistic, false) or Map.get(d, :queued, false),
      do: %{state | printed_inputs: Map.put(state.printed_inputs, id, text)},
      else: %{state | printed_inputs: Map.delete(state.printed_inputs, id)}
  end

  # A log written before `user_input` carried the id prints each copy it has.
  defp print(%{type: :input, agent_path: p, data: d}, state),
    do: say(state, p, "< #{d.content}")

  # The protocol says a tool started as its own event; the message that asked for it
  # carries text only.
  defp print(%{type: :tool_started, agent_path: p, data: d}, state),
    do: say(state, p, "→ #{d.name} #{Jason.encode!(d.input)}")

  defp print(%{type: :tool_call_completed, agent_path: p, data: d}, state) do
    say(state, p, "#{if d.ok, do: "✓", else: "✗"} #{d.call_id}: #{String.slice(d.content, 0, 400)}")
  end

  # A failed model request ends the turn, so it is the reason a run exits 1 and has to be
  # on screen, with what the call can be looked up by at its gateway, and the next step
  # where there is an obvious one.
  defp print(%{type: :llm_error, agent_path: p, data: d}, state) do
    line(state, p, "model error: #{d.message}")

    if lookup = ModelError.lookup(d), do: say(state, p, lookup)

    case ModelError.next_step(d) do
      nil -> state
      step -> say(state, p, step)
    end
  end

  # A delegation a person asked to see first (root Decision 850) is denied like any other
  # request with nobody to ask, and `--auto-approve` does not answer it: the line says so.
  defp print(
         %{type: :approval_requested, agent_path: p, data: %{delegation: %{} = gate} = d},
         state
       ) do
    line(
      state,
      p,
      "delegation to #{gate["agent"]} asks first (delegation.ask, or its definition's " <>
        "delegation: ask); headless mode denies it, and --auto-approve does not answer it"
    )

    Client.approve(state.session_id, d.call_id, :deny)
    state
  end

  # An agent's publication asks who reads a new one, which headless mode has nobody to say:
  # the line says what it is and who the agent proposed read it (a new version, who reads
  # it now, which it keeps), and it is denied like any other request. A new one the agent
  # named no visibility for, `--auto-approve` could not answer either.
  defp print(
         %{type: :approval_requested, agent_path: p, data: %{publication: %{} = publication} = d},
         state
       ) do
    files = publication["files"]

    files =
      if is_integer(files),
        do: "#{Words.count(files, "file")}",
        else: "files"

    proposal =
      case publication do
        %{"id" => id} when is_binary(id) ->
          "a new version of #{id}, read by #{publication["access"] || "whoever reads it now"}; " <>
            "headless mode denies it (use --auto-approve)"

        %{"visibility" => nil} ->
          "the agent named nobody, so --auto-approve would not have answered it either"

        _named ->
          "proposed for #{readers(publication)}#{owned_by(publication)}; headless mode denies it (use --auto-approve)"
      end

    line(
      state,
      p,
      "publish_artifact asks whom “#{publication["title"] || "untitled"}” (#{publication["kind"] || "file"}, #{files}) is for: #{proposal}"
    )

    Client.approve(state.session_id, d.call_id, :deny)
    state
  end

  # One a per-tool rule asks about (root #658) says so: `--auto-approve` does not answer it.
  defp print(
         %{type: :approval_requested, agent_path: p, data: %{rule: %{"rule" => rule}} = d},
         state
       ) do
    line(
      state,
      p,
      "approval needed for #{d.name}, asked by the rule ask #{rule}; headless mode denies it"
    )

    Client.approve(state.session_id, d.call_id, :deny)
    state
  end

  defp print(%{type: :approval_requested, agent_path: p, data: d}, state) do
    line(state, p, "approval needed for #{d.name}; headless mode denies it (use --auto-approve)")
    Client.approve(state.session_id, d.call_id, :deny)
    state
  end

  # A headless run has nobody to ask. With options offered the first is the least
  # surprising stand-in (models list them best-first); without any, the branch is
  # told to use its judgement so the run can rest rather than block forever. Of several
  # asked at once each is answered so, and an optional one without options left blank.
  defp print(%{type: :question_asked, agent_path: p, data: %{questions: parts} = d}, state) do
    answers =
      for part <- parts, answer = stand_in(part), answer != nil, into: %{}, do: {part.id, answer}

    for part <- parts do
      said = if answer = answers[part.id], do: "answered #{inspect(answer)}", else: "left blank"
      line(state, p, "question: #{part.question} (headless: #{said})")
    end

    Client.answer(state.session_id, d.call_id, answers)
    state
  end

  defp print(%{type: :question_asked, agent_path: p, data: d}, state) do
    answer = stand_in(%{options: d[:options], required: true})

    line(state, p, "question: #{d.question} (headless: answered #{inspect(answer)})")
    Client.answer(state.session_id, d.call_id, answer)
    state
  end

  # Without this the branch waits for an answer nobody can type and the run never
  # rests. Stopping is the safe default: a headless run has a budget for a reason. The
  # budget question is a question (Decision 120), so it is answered as one, with the
  # word the harness reads as a stop, once it has been asked: the item that comes with
  # the question's options. The harness says the budget ran out a moment before it asks,
  # and a stop sent in between answered no question, so the run waited for good. The
  # line is said when either comes first.
  defp print(%{type: :budget_ask_started, agent_path: p, data: d}, state) do
    state = budget_said(state, p, d)

    if d[:options] in [nil, []] or state.budgets[d.call_id] == :stopped do
      state
    else
      Client.answer(state.session_id, d.call_id, "stop")
      %{state | budgets: Map.put(state.budgets, d.call_id, :stopped)}
    end
  end

  # A warning does not stop anything; it is the one line a headless run gets while
  # there is still budget left to raise.
  defp print(%{type: :budget_warning, agent_path: p, data: d}, state),
    do: say(state, p, "warning: #{d[:detail] || d.dimension} used")

  defp print(%{type: :notice, agent_path: p, data: d}, state), do: say(state, p, d.text)

  # The harness's own word, as the window shows it: a finish's summary, a compaction, a
  # budget, a reply cut or empty and the note the model was given about it, the session
  # going dormant or coming back.
  defp print(%{type: :remote_note, agent_path: p, data: d}, state), do: say(state, p, d.text)

  defp print(%{type: :branch_spawned, agent_path: p, data: d}, state),
    do: say(state, p, "spawned /#{d.name} (#{d.isolation})")

  # A saved `AI!` or `AI?` comment and the branch it started, in the line the screen puts
  # under itself (root Decisions 844 and 852): the branch is a session of its own, which a
  # headless run of this one does not follow.
  defp print(%{type: :watch_triggered, agent_path: p, data: d}, state),
    do: say(state, p, Model.watch_line(d))

  # What the turn cost, in the line the window puts under it (Decisions 139 and 144): the
  # event that ends a turn carries it and a live `agent_state` never does, so it is printed
  # once, after the turn's reply and before the line saying why the run ended. A turn that
  # made no call says nothing.
  defp print(
         %{type: :agent_state, agent_path: p, seq: seq, data: %{turn: %{calls: n} = turn}},
         state
       )
       when is_integer(seq) and n > 0,
       do: say(state, p, Model.turn_line(turn))

  defp print(_event, state), do: state

  defp stand_in(part) do
    case List.wrap(part[:options]) do
      [%{label: label} | _] -> label
      _ -> if part.required, do: "No user is available; proceed with your best judgement."
    end
  end

  defp budget_said(state, p, d) do
    if Map.has_key?(state.budgets, d.call_id) do
      state
    else
      detail = if d[:detail], do: " (#{d.detail})", else: ""

      line(
        state,
        p,
        "budget exhausted#{detail}; headless mode stops here (raise the budget to go further)"
      )

      %{state | budgets: Map.put(state.budgets, d.call_id, :said)}
    end
  end

  # Every line carries the prefix, not just the first: a tool result is routinely
  # several lines long (a command's output leads with its exit code), and a bare
  # continuation line is unattributable when several branches print at once.
  # Who a new publication would be read by: the organisation switch and its teams.
  defp readers(publication) do
    org = if publication["visibility"] == "organisation", do: ["the whole organisation"], else: []
    teams = Enum.map(List.wrap(publication["teams"]), &"team #{&1}")

    case org ++ teams do
      [] -> "only the person"
      parts -> Words.and_list(parts)
    end
  end

  # Whose a new publication would be: the one team's where the agent said so.
  defp owned_by(%{"owner" => "team", "teams" => [_]}), do: ", owned by the team"
  defp owned_by(_publication), do: ", owned by the person"

  defp line(state, path, text) do
    text
    |> to_string()
    |> String.split("\n")
    |> Enum.each(&IO.puts(state.io, "#{path}> #{&1}"))
  end

  defp say(state, path, text) do
    line(state, path, text)
    state
  end
end
