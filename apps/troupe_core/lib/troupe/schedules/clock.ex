defmodule Troupe.Schedules.Clock do
  @moduledoc """
  The daemon's clock for the schedules on this computer (`Troupe.Schedules`, #1282): at
  each minute while the daemon is up, every schedule that is on and whose cron names that
  minute (UTC) starts a session. A minute the daemon was not up for is not made up: a
  daemon that was down, or a computer that slept, fires at the next minute its cron names,
  and the record says nothing of what it missed.

  **A run** is a session started as `troupe run --headless` starts one, in the schedule's
  workspace with its prompt as the first message, by this process and not by a client:

    * its `allow` is the session's own layer of per-tool rules (`Troupe.Schedules.rules/1`),
      beside the files' and never instead, so their `ask` or `deny` still holds;
    * every other call that asks is answered no at once (`approvals: deny`), with
      `auto_approve` off whatever a file says, and the refusal is in the session's log;
    * its turns are capped at `max_turns` and its spend at `budget_micros`: the turns by the
      session's own budget, which stops rather than asks; the spend here, by what each call
      the log records cost, the turn cancelled once it reaches the budget (a call nobody
      priced costs nothing here, as it does in every listing);
    * its origin is `schedule`, named, so its row says what started it.

  The run's end is written as the schedule's `last_run`: done, refused (with nobody to ask),
  over its budget, out of turns, ended short, failed, cancelled. A firing while the last
  run's session is still awake starts nothing and is written as `last_skip`, `previous run
  awake`. A run under way when the daemon stopped is written `interrupted` when it next
  starts, and one whose session is still awake then is followed again.

  Nothing here calls a plane. `:on_start` is told each run's session id before it starts,
  which the daemon uses to put it under Local only, so nothing the session does reaches one
  either. `:on_change` is called after each change to the record, which the daemon tells
  its clients.

  Options: `:state_dir`; `:now`, the clock (`DateTime.utc_now/0`); `:timer`, `false` for a
  test that ticks it by hand (`tick/2`); `:session`, options merged into each run's start,
  for a test's model; `:on_start`; `:on_change`; `:principal`, whose computer it is; `:name`.
  """

  use GenServer

  alias Troupe.Agent.BudgetQuestion
  alias Troupe.Protocol.{Cron, Digest, Event, Origin, Principal, Words}
  alias Troupe.Schedules
  alias Troupe.Sessions.Index

  require Logger

  @type outcome :: {:started, String.t()} | {:skipped, String.t()} | {:not_started, String.t()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Fire what is due at the minute of `at`: each schedule that is on and whose cron names it.
  A minute is fired once, however often it is ticked. The names fired, each with how.
  """
  @spec tick(GenServer.server(), DateTime.t()) :: [{String.t(), outcome()}]
  def tick(server \\ __MODULE__, %DateTime{} = at),
    do: GenServer.call(server, {:tick, at}, 30_000)

  @doc """
  Fire one schedule now, on or off, for trying it: `{:started, session_id}`, `{:skipped,
  reason}` while its last run is awake, `{:not_started, sentence}`, or `{:error,
  :not_found}`.
  """
  @spec run_now(GenServer.server(), String.t()) :: outcome() | {:error, :not_found}
  def run_now(server \\ __MODULE__, name), do: GenServer.call(server, {:run_now, name}, 30_000)

  @doc "Whether the clock is running here: a daemon that is up, and not a pod."
  @spec running?(GenServer.server()) :: boolean()
  def running?(server \\ __MODULE__), do: GenServer.whereis(server) != nil

  # -- server ---------------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    Process.set_label("troupe schedules")

    state = %{
      state_dir: Keyword.get(opts, :state_dir),
      now: Keyword.get(opts, :now, &DateTime.utc_now/0),
      timer: Keyword.get(opts, :timer, true),
      session: Keyword.get(opts, :session, []),
      on_start: Keyword.get(opts, :on_start, fn _session_id -> :ok end),
      on_change: Keyword.get(opts, :on_change, fn -> :ok end),
      principal: Keyword.get(opts, :principal, &principal/0),
      last_minute: nil,
      runs: %{}
    }

    state = adopt(state)
    if state.timer, do: arm(state)
    {:ok, state}
  end

  @impl GenServer
  def handle_call({:tick, at}, _from, state) do
    {fired, state} = due(state, minute(at))
    {:reply, fired, state}
  end

  def handle_call({:run_now, name}, _from, state) do
    case Schedules.get(name, store(state)) do
      nil ->
        {:reply, {:error, :not_found}, state}

      schedule ->
        {outcome, state} = fire(state, schedule, minute(state.now.()))
        {:reply, outcome, state}
    end
  end

  @impl GenServer
  def handle_info(:tick, state) do
    {_fired, state} =
      try do
        due(state, minute(state.now.()))
      rescue
        exception ->
          Logger.error(
            "troupe: the schedules' clock failed this minute: #{Exception.message(exception)}"
          )

          {[], state}
      end

    arm(state)
    {:noreply, state}
  end

  def handle_info({:troupe_event, session_id, %Event{} = event}, state) do
    case state.runs do
      %{^session_id => run} -> {:noreply, follow(state, session_id, run, event)}
      _other -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # -- firing ---------------------------------------------------------------------

  defp due(%{last_minute: minute} = state, minute), do: {[], state}

  defp due(state, minute) do
    state = %{state | last_minute: minute}

    state
    |> store()
    |> Schedules.list()
    |> Enum.filter(&(&1["enabled"] == true and names?(&1["cron"], minute)))
    |> Enum.reduce({[], state}, fn schedule, {fired, state} ->
      {outcome, state} = fire(state, schedule, minute)
      {[{schedule["name"], outcome} | fired], state}
    end)
    |> then(fn {fired, state} -> {Enum.reverse(fired), state} end)
  end

  defp names?(cron, minute) do
    case Cron.parse(cron) do
      {:ok, parsed} -> Cron.matches?(parsed, minute)
      {:error, _reason} -> false
    end
  end

  defp fire(state, schedule, at) do
    name = schedule["name"]

    case awake(state, schedule) do
      {:awake, session_id} ->
        reason = "previous run awake"

        _ =
          Schedules.skipped(
            name,
            %{"at" => iso(at), "reason" => reason, "session_id" => session_id},
            store(state)
          )

        state.on_change.()
        {{:skipped, reason}, state}

      :asleep ->
        start(state, schedule, at)
    end
  end

  # The last run's session, while its tree runs: this clock follows it, or the index says
  # it is up (a person woke it, or it is resting before it sleeps).
  defp awake(state, %{"last_run" => %{"session_id" => session_id}}) when is_binary(session_id) do
    if Map.has_key?(state.runs, session_id) or
         match?(%{state: :active}, Troupe.get_session(session_id)),
       do: {:awake, session_id},
       else: :asleep
  end

  defp awake(_state, _schedule), do: :asleep

  defp start(state, schedule, at) do
    name = schedule["name"]
    session_id = Troupe.Session.generate_id()
    # Before the start: a session given its prompt at the start is at work inside it.
    :ok = Troupe.subscribe(session_id)
    :ok = state.on_start.(session_id)

    case started(session_opts(state, schedule, session_id, at)) do
      {:ok, _session} ->
        run = %{
          "at" => iso(at),
          "session_id" => session_id,
          "ended" => "running",
          "detail" => nil
        }

        _ = Schedules.record(name, run, store(state))
        state.on_change.()

        followed = %{
          name: name,
          budget: schedule["budget_micros"],
          max_turns: schedule["max_turns"],
          spent: 0,
          refused: 0,
          failed: false,
          stopping: nil
        }

        {{:started, session_id}, %{state | runs: Map.put(state.runs, session_id, followed)}}

      {:error, reason} ->
        :ok = Troupe.unsubscribe(session_id)
        sentence = start_error(reason)

        run = %{
          "at" => iso(at),
          "session_id" => nil,
          "ended" => "not_started",
          "detail" => sentence
        }

        _ = Schedules.record(name, run, store(state))
        state.on_change.()
        {{:not_started, sentence}, state}
    end
  end

  # A start that raises is a run that did not start, said as one, and not the clock's end.
  defp started(opts) do
    Troupe.start_session(opts)
  rescue
    exception -> {:error, Exception.message(exception)}
  end

  defp session_opts(state, schedule, session_id, at) do
    name = schedule["name"]
    given = state.session

    origin =
      Origin.schedule(name,
        at: iso(at),
        payload_digest: Digest.tagged(schedule["prompt"]),
        principal: state.principal.()
      )

    by = {:session, "the schedule #{name}"}

    # The run's own, over anything else given: a run is a headless run, as the model's
    # provider is told; nobody is there to answer, so what asks is answered no and nothing
    # else approves on its own: the allow list is the only thing that runs a tool unasked.
    own = [
      client: "headless",
      auto_approve: false,
      approvals: :deny,
      permissions: Schedules.rules(schedule),
      max_turns: schedule["max_turns"],
      budget_asks: false
    ]

    overrides = Keyword.drop(Keyword.get(given, :config_overrides, []), Keyword.keys(own)) ++ own

    [
      workspace: schedule["workspace"],
      task: schedule["prompt"],
      session_id: session_id,
      origin: origin,
      config_overrides: overrides,
      config_sources: %{auto_approve: by, approvals: by, max_turns: by, budget_asks: by}
    ]
    |> then(&if(schedule["agent"], do: Keyword.put(&1, :agent, schedule["agent"]), else: &1))
    |> Keyword.merge(Keyword.delete(given, :config_overrides))
  end

  # -- following a run -------------------------------------------------------------

  defp follow(state, session_id, run, %Event{} = event) do
    run = %{run | spent: run.spent + Index.cost_micros(event)}
    run = count(run, event)
    run = over_budget(session_id, run)

    case ending(run, event) do
      nil ->
        %{state | runs: Map.put(state.runs, session_id, run)}

      {ended, detail} ->
        changes = %{
          "ended" => ended,
          "detail" => detail,
          "ended_at" => iso(state.now.()),
          "spent_micros" => run.spent
        }

        _ = Schedules.ended(run.name, session_id, changes, store(state))
        state.on_change.()
        :ok = Troupe.unsubscribe(session_id)
        %{state | runs: Map.delete(state.runs, session_id)}
    end
  end

  # What was asked of nobody, anywhere in the session, and a root whose model failed.
  defp count(run, %Event{type: "approval_requested", ephemeral?: false}),
    do: %{run | refused: run.refused + 1}

  defp count(run, %Event{type: "llm_error", agent: ["root"], ephemeral?: false}),
    do: %{run | failed: true}

  defp count(run, %Event{type: "llm_response", agent: ["root"], ephemeral?: false}),
    do: %{run | failed: false}

  defp count(run, _event), do: run

  # Spent as much as it may: the turn is cancelled, once.
  defp over_budget(session_id, %{stopping: nil, spent: spent, budget: budget} = run)
       when spent >= budget do
    _ = Troupe.cancel(session_id)
    %{run | stopping: :over_budget}
  end

  defp over_budget(_session_id, run), do: run

  # The root at rest, as the log says it: its turn ended, it was done, or it was cancelled.
  defp ending(run, %Event{agent: ["root"], ephemeral?: false, type: type, data: data})
       when type in ["turn_ended", "agent_done", "cancelled"] do
    cond do
      type == "turn_ended" and data["reason"] == "waiting" ->
        nil

      run.stopping == :over_budget ->
        {"over_budget",
         "stopped at its budget of #{money(run.budget)}, having spent #{money(run.spent)}"}

      true ->
        stopped(type, data["reason"], data, run) || finished(run)
    end
  end

  defp ending(_run, _event), do: nil

  # What the event itself says stopped the run, where it says one.
  defp stopped("agent_done", "budget_exhausted", %{"limit" => "max_turns"}, run),
    do: {"turns_spent", "stopped at its #{Words.count(run.max_turns, "turn")}"}

  defp stopped("agent_done", "budget_exhausted", data, _run),
    do: {"ended_short", "stopped at its #{data["limit"]} limit"}

  defp stopped("agent_done", reason, _data, _run) when reason not in [nil, "finished"],
    do: {"ended_short", "the agent ended #{reason}"}

  defp stopped("turn_ended", "agent_failed", data, _run),
    do: {"failed", crashed(data["detail"])}

  defp stopped("turn_ended", "tool_failures", _data, _run),
    do: {"ended_short", "a tool kept failing, and the harness stopped the turn"}

  defp stopped("cancelled", _reason, _data, _run), do: {"cancelled", "the turn was cancelled"}
  defp stopped(_type, _reason, _data, _run), do: nil

  # A run that came to rest by itself: what its turns met on the way.
  defp finished(run) do
    cond do
      run.failed -> {"failed", "the model request failed"}
      run.refused > 0 -> {"refused", refusals(run.refused)}
      true -> {"done", nil}
    end
  end

  defp refusals(1),
    do: "an approval was refused, with nobody to ask; its allow list is what runs a tool unasked"

  defp refusals(n),
    do:
      "#{n} approvals were refused, with nobody to ask; its allow list is what runs a tool unasked"

  defp crashed(detail) when is_binary(detail) and detail != "",
    do: "the agent kept crashing, and its session stopped: " <> hd(String.split(detail, "\n"))

  defp crashed(_detail), do: "the agent kept crashing, and its session stopped"

  defp money(micros), do: BudgetQuestion.money(micros)

  # A run the record says is under way, as this clock starts: followed again where its
  # session is still awake, its spend so far read from its log; written `interrupted` where
  # it is not, since the daemon that started it stopped before it ended.
  defp adopt(state) do
    state
    |> store()
    |> Schedules.list()
    |> Enum.reduce(state, fn
      %{"name" => name, "last_run" => %{"ended" => "running", "session_id" => sid}} = schedule,
      state
      when is_binary(sid) ->
        if match?(%{state: :active}, Troupe.get_session(sid)) do
          :ok = Troupe.subscribe(sid)
          spent = sid |> Troupe.events() |> Enum.map(&Index.cost_micros/1) |> Enum.sum()

          run = %{
            name: name,
            budget: schedule["budget_micros"],
            max_turns: schedule["max_turns"],
            spent: spent,
            refused: 0,
            failed: false,
            stopping: nil
          }

          %{state | runs: Map.put(state.runs, sid, run)}
        else
          changes = %{"ended" => "interrupted", "detail" => "the daemon stopped before it ended"}
          _ = Schedules.ended(name, sid, changes, store(state))
          state
        end

      _schedule, state ->
        state
    end)
  rescue
    exception ->
      Logger.error(
        "troupe: the schedules' runs under way could not be read: #{Exception.message(exception)}"
      )

      state
  end

  # -- time -----------------------------------------------------------------------

  # The next tick a moment after the next minute begins, so the minute it reads is that one.
  defp arm(state) do
    now = state.now.()
    {micro, _precision} = now.microsecond
    ms = 60_000 - (now.second * 1000 + div(micro, 1000)) + 50
    Process.send_after(self(), :tick, ms)
  end

  defp minute(%DateTime{} = at), do: %{at | second: 0, microsecond: {0, 0}}

  defp iso(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp store(state), do: [state_dir: state.state_dir]

  # Whose computer it is: the person linked, else the operating system's user, as a local
  # connection's principal is.
  defp principal do
    user = System.get_env("USER") || System.get_env("USERNAME") || "local"
    Principal.of(Troupe.Identity.principal(user)["subject"])
  end

  defp start_error({:not_a_directory, path}),
    do: "#{Troupe.Paths.display(path)} is not a directory"

  defp start_error({:unknown_agent, name}), do: "there is no agent named #{name} in its workspace"

  defp start_error({:not_on_profile, name}),
    do: "#{name} is not on this profile: its agents rule takes it away"

  defp start_error(%Troupe.Config.Error{} = error), do: Exception.message(error)
  defp start_error(sentence) when is_binary(sentence), do: sentence
  defp start_error(other), do: inspect(other)
end
