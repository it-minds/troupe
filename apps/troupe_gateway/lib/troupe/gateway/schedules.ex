defmodule Troupe.Gateway.Schedules do
  @moduledoc """
  `schedule.list`, `schedule.put`, `schedule.set`, `schedule.remove` and `schedule.run`: the
  schedules on this computer (#1282), each a prompt the daemon starts a session on at the
  times its cron says (`Troupe.Schedules`, `Troupe.Schedules.Clock`); and `daemon.login.set`,
  which turns starting the daemon at login on or off, since a schedule fires only while the
  daemon is up.

  The daemon's alone, as `mcp.*` and `agents.put` are: the table is this computer's, its
  runs are sessions here, and nothing in it calls a plane. A pod answers each with
  `forbidden`, saying a schedule there is a plane's trigger. Every client attached hears a
  change as `schedules.changed`, a run starting or ending among them, so the desktop app's
  page follows what the terminal did.

  A listing says, beside the schedules, whether the daemon starts at login (`at_login`):
  where it does not, a schedule fires only while something keeps the daemon up, which each
  client says beside the list with the way to turn it on.
  """

  alias Troupe.Gateway.Connections
  alias Troupe.Protocol.Error
  alias Troupe.Schedules
  alias Troupe.Schedules.Clock
  alias Troupe.StartAtLogin

  @type outcome :: {:ok, map()} | {:error, Error.t()}

  @doc "Dispatch one of the six."
  @spec call(String.t(), map()) :: outcome()
  def call("schedule.list", _params), do: on_the_daemon(&list/0)
  def call("schedule.put", params), do: on_the_daemon(fn -> put(params) end)
  def call("schedule.set", params), do: on_the_daemon(fn -> set(params) end)
  def call("schedule.remove", params), do: on_the_daemon(fn -> remove(params) end)
  def call("schedule.run", params), do: on_the_daemon(fn -> run(params) end)
  def call("daemon.login.set", params), do: on_the_daemon(fn -> login(params) end)
  def call(method, _params), do: {:error, Error.new(:method_not_found, %{method: method})}

  @doc "Tell every client attached that the schedules changed: one put, a run begun or ended."
  @spec changed() :: :ok
  def changed, do: Connections.broadcast("schedules.changed", %{})

  # -- the methods ------------------------------------------------------------------

  defp list do
    now = DateTime.utc_now()

    {:ok,
     %{
       "schedules" => Enum.map(Schedules.list(), &row(&1, now)),
       "at_login" => StartAtLogin.enabled?()
     }}
  end

  defp put(params) do
    fields = Map.take(params, ~w(name cron agent workspace prompt allow budget_micros max_turns))

    case Schedules.put(fields) do
      {:ok, schedule, created?} ->
        changed()
        {:ok, %{"schedule" => row(schedule, DateTime.utc_now()), "created" => created?}}

      {:error, field, sentence} ->
        {:error, Error.new(:invalid_params, %{field: field, reason: sentence})}
    end
  end

  defp set(params) do
    with {:ok, name} <- required(params, "name"),
         {:ok, on?} <- boolean(params, "enabled") do
      case Schedules.set_enabled(name, on?) do
        {:ok, schedule} ->
          changed()
          {:ok, %{"schedule" => row(schedule, DateTime.utc_now())}}

        {:error, :not_found} ->
          not_found(name)
      end
    end
  end

  defp remove(params) do
    with {:ok, name} <- required(params, "name") do
      case Schedules.remove(name) do
        :ok ->
          changed()
          {:ok, %{"name" => name, "removed" => true}}

        {:error, :not_found} ->
          not_found(name)
      end
    end
  end

  # Once now, on or off, for trying it; while its last run is awake it starts nothing, as a
  # firing would not.
  defp run(params) do
    with {:ok, name} <- required(params, "name") do
      case Clock.run_now(name) do
        {:started, session_id} ->
          {:ok, %{"name" => name, "outcome" => "started", "session_id" => session_id}}

        {:skipped, reason} ->
          {:ok, %{"name" => name, "outcome" => "skipped", "reason" => reason}}

        {:not_started, sentence} ->
          {:ok, %{"name" => name, "outcome" => "not_started", "reason" => sentence}}

        {:error, :not_found} ->
          not_found(name)
      end
    end
  end

  # The entry that starts the daemon at login, written or taken away, as `troupe daemon login
  # on|off` does: the next login starts a daemon that stays up, and nothing starts now.
  defp login(params) do
    with {:ok, on?} <- boolean(params, "at_login") do
      at_login(if(on?, do: StartAtLogin.enable(), else: StartAtLogin.disable()))
    end
  end

  defp at_login({:ok, status}) do
    changed()
    {:ok, status}
  end

  defp at_login({:error, sentence}),
    do: {:error, Error.new(:unavailable, %{reason: sentence})}

  # -- shapes ---------------------------------------------------------------------------

  defp row(schedule, now), do: Map.put(schedule, "next_at", Schedules.next_at(schedule, now))

  defp on_the_daemon(fun) do
    if Clock.running?(),
      do: fun.(),
      else:
        {:error,
         Error.new(:forbidden, %{
           reason:
             "schedules are kept by the daemon on a person's computer; on the platform a " <>
               "prompt on a schedule is a trigger"
         })}
  end

  defp not_found(name),
    do:
      {:error,
       Error.new(:not_found, %{
         kind: "schedule",
         name: name,
         reason: "there is no schedule named #{name}"
       })}

  defp required(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, Error.new(:invalid_params, %{field: key, missing: key, reason: "required"})}
    end
  end

  defp boolean(params, key) do
    case Map.get(params, key) do
      value when is_boolean(value) -> {:ok, value}
      _ -> {:error, Error.new(:invalid_params, %{field: key, reason: "#{key} is true or false"})}
    end
  end
end
