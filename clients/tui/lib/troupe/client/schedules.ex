defmodule Troupe.Client.Schedules do
  @moduledoc """
  The schedules on this computer in the terminal (root #1282): a prompt the daemon starts a
  session on at the times a cron says (five fields, UTC), while it is up, with its own allow
  list, budget and turn cap, and a record of its last run. Asked of this machine's daemon
  (`schedule.list`, `.put`, `.set`, `.remove`, `.run`), whichever session the terminal shows:
  a schedule is the computer's, not a session's.

  `troupe schedule` changes them from the command line (`Troupe.CLI.Schedule`); `/schedules`
  lists them in the terminal, and `/schedules NAME` opens the session of NAME's last run.
  Both say them in the lines here. Where the daemon does not start at login, the list says a
  schedule fires only while the daemon is up, and how to turn starting at login on.
  """

  alias Troupe.Client.Daemon.Link
  alias Troupe.Paths

  @type call :: (String.t(), map() -> {:ok, map()} | {:error, term()})

  @doc ~s(What the daemon lists: `{:ok, %{"schedules" => [...], "at_login" => boolean}}`, or why not.)
  @spec list(call()) :: {:ok, map()} | {:error, String.t()}
  def list(call \\ &Link.call/2), do: ask(call, "schedule.list", %{})

  @doc "Put one: a new name makes it, a name there edits it with the fields sent."
  @spec put(map(), call()) :: {:ok, map()} | {:error, String.t()}
  def put(fields, call \\ &Link.call/2),
    do: ask(call, "schedule.put", Map.put(fields, "command_id", command_id()))

  @doc "Switch one on or off."
  @spec set(String.t(), boolean(), call()) :: {:ok, map()} | {:error, String.t()}
  def set(name, on?, call \\ &Link.call/2),
    do: ask(call, "schedule.set", %{"name" => name, "enabled" => on?, "command_id" => command_id()})

  @doc "Take one away; its runs' sessions stay."
  @spec remove(String.t(), call()) :: {:ok, map()} | {:error, String.t()}
  def remove(name, call \\ &Link.call/2),
    do: ask(call, "schedule.remove", %{"name" => name, "command_id" => command_id()})

  @doc "Fire one once now, on or off, for trying it."
  @spec run_now(String.t(), call()) :: {:ok, map()} | {:error, String.t()}
  def run_now(name, call \\ &Link.call/2),
    do: ask(call, "schedule.run", %{"name" => name, "command_id" => command_id()})

  # -- words ----------------------------------------------------------------------------

  @doc """
  The list as lines: each schedule's own, then, where the daemon does not start at login,
  the line that says a schedule fires only while it is up.
  """
  @spec lines(map(), DateTime.t()) :: [String.t()]
  def lines(%{"schedules" => []} = listed, _now) do
    [
      ~s(no schedules on this computer: troupe schedule add NAME --cron "0 7 * * 1-5" --prompt "..." puts one)
      | up_line(listed)
    ]
  end

  def lines(%{"schedules" => schedules} = listed, now) do
    Enum.flat_map(schedules, &schedule_lines(&1, now)) ++ up_line(listed)
  end

  @doc "The line where a schedule fires only while the daemon is up, or none."
  @spec up_line(map()) :: [String.t()]
  def up_line(%{"at_login" => true}), do: []

  def up_line(_listed),
    do: ["runs only while the daemon is up: turn on start at login with troupe daemon login on"]

  @doc "One schedule as lines: its name, switch and time; where and what; its last run and skip."
  @spec schedule_lines(map(), DateTime.t()) :: [String.t()]
  def schedule_lines(s, now) do
    switch = if s["enabled"], do: "on", else: "off"
    next = if s["enabled"] && s["next_at"], do: ", next #{when_at(s["next_at"], now)}", else: ""

    [
      "#{s["name"]}: #{switch}, #{s["cron"]} (UTC)#{next}",
      "  in #{Paths.display(s["workspace"])}#{agent(s["agent"])}; #{allow(s["allow"])}; " <>
        "#{money(s["budget_micros"])} and #{s["max_turns"]} turns a run",
      "  " <> last_run(s["last_run"], now)
    ] ++ skip(s["last_skip"], now)
  end

  @doc "A schedule's last run in words: when, how it ended, and its session."
  @spec last_run(map() | nil, DateTime.t()) :: String.t()
  def last_run(nil, _now), do: "no run yet"

  def last_run(%{"ended" => "not_started"} = run, now),
    do: "last run #{when_at(run["at"], now)}: not started, #{run["detail"]}"

  def last_run(run, now) do
    detail = if run["detail"], do: ", #{run["detail"]}", else: ""

    "last run #{when_at(run["at"], now)}: #{ended(run["ended"])}#{detail}; session #{run["session_id"]}"
  end

  @doc "How a run ended, in a word or two."
  @spec ended(String.t() | nil) :: String.t()
  def ended("running"), do: "running"
  def ended("done"), do: "done"
  def ended("refused"), do: "refused"
  def ended("over_budget"), do: "over its budget"
  def ended("turns_spent"), do: "out of turns"
  def ended("ended_short"), do: "ended short"
  def ended("failed"), do: "failed"
  def ended("cancelled"), do: "cancelled"
  def ended("interrupted"), do: "interrupted"
  def ended(other), do: to_string(other)

  @doc "What a put answers, in a line."
  @spec put_line(map()) :: String.t()
  def put_line(%{"schedule" => s, "created" => created?}) do
    made = if created?, do: "is on", else: "is changed"
    next = if s["next_at"] && s["enabled"], do: "; it runs next at #{s["next_at"]}", else: ""
    "#{s["name"]} #{made}#{next}"
  end

  @doc "What a run now answers, in a line."
  @spec run_line(map()) :: String.t()
  def run_line(%{"outcome" => "started", "name" => name, "session_id" => sid}),
    do: "#{name} started session #{sid}; troupe schedule list says how it ends"

  def run_line(%{"outcome" => "skipped", "name" => name, "reason" => reason}),
    do: "#{name} did not start: #{reason}"

  def run_line(%{"outcome" => "not_started", "name" => name, "reason" => reason}),
    do: "#{name} did not start: #{reason}"

  @doc "The session of a schedule's last run, by name, from a listing; or why there is none."
  @spec last_session(map(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def last_session(%{"schedules" => schedules}, name) do
    case Enum.find(schedules, &(&1["name"] == name)) do
      nil -> {:error, "no schedule named #{name}; /schedules lists them"}
      %{"last_run" => %{"session_id" => sid}} when is_binary(sid) -> {:ok, sid}
      _ -> {:error, "#{name} has not run yet: troupe schedule run-now #{name} tries it"}
    end
  end

  defp money(micros) when is_integer(micros),
    do: "$" <> :erlang.float_to_binary(micros / 1_000_000, decimals: 2)

  defp money(_none), do: "no budget"

  defp agent(nil), do: ""
  defp agent(name), do: ", agent #{name}"

  defp allow([]), do: "nothing allowed unasked"
  defp allow(rules), do: "allows " <> Enum.join(rules, ", ")

  defp skip(%{"at" => at, "reason" => reason}, now),
    do: ["  skipped #{when_at(at, now)}: #{reason}"]

  defp skip(_none, _now), do: []

  # A minute in UTC, as the cron says it, with the day where it is not today's.
  defp when_at(iso, now) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _offset} ->
        hm = Calendar.strftime(at, "%H:%M UTC")

        if Date.compare(DateTime.to_date(at), DateTime.to_date(now)) == :eq,
          do: "today #{hm}",
          else: Calendar.strftime(at, "%Y-%m-%d ") <> hm

      _ ->
        iso
    end
  end

  defp when_at(_none, _now), do: "at no time"

  defp ask(call, method, params) do
    case call.(method, params) do
      {:ok, %{} = answer} ->
        {:ok, answer}

      {:error, reason} when is_binary(reason) ->
        {:error,
         String.replace(reason, ~r/^(unavailable|invalid_params|forbidden|not_found): /, "")}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  defp command_id, do: Troupe.Remote.RPC.command_id()
end
