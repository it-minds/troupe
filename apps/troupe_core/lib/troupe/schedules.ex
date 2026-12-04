defmodule Troupe.Schedules do
  @moduledoc """
  A person's schedules on this computer (#1282): a prompt the daemon starts a session on at
  the times a cron says, while it is up. The table is `schedules.json` in the state
  directory, beside `sessions/`, one map per schedule:

      name           lower-case letters, digits and hyphens, unique; what a run's session
                     row names as its origin
      cron           five fields, UTC (`Troupe.Protocol.Cron`, the plane's reading too)
      agent          the agent a run starts on, or nil for the workspace's default
      workspace      the directory a run works in, an absolute path that exists
      prompt         what each run is asked, at most 64 KiB
      allow          per-tool rules a run takes unasked (`shell(git)`, `web_fetch`,
                     `mcp(x.y)`), at most 16, each read by `Troupe.Protocol.PermissionRule`
      budget_micros  what one run may spend, 1 000 000 unless given, at most 50 000 000
      max_turns      the turns one run may take, 40 unless given, at most 200
      enabled        whether the clock fires it; a new one is on
      created_at     when it was first put
      last_run       `{at, session_id, ended, detail}` of the newest run, or nil
      last_skip      `{at, reason}` of the newest firing that started nothing, or nil

  Every write is the whole file, written atomically (`Troupe.Paths.write_atomic/3`) under
  one lock, so the clock recording a run and a person editing a schedule never lose each
  other's change. A file that cannot be read is no schedules, said in the log: a schedule
  nobody can read is one the clock cannot fire either.

  The maps are keyed by strings: they go on the wire as they are.
  """

  alias Troupe.Config.Permissions
  alias Troupe.Paths
  alias Troupe.Protocol.{Allowance, Cron, PermissionRule}

  require Logger

  @type schedule :: %{String.t() => term()}

  @name ~r/\A[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?\z/
  @max_prompt 64 * 1024
  @max_rules 16
  @default_budget 1_000_000
  @max_budget 50_000_000
  @max_turns 200

  # What a run's end is recorded as, each with the line a list says it in.
  @endings ~w(running done refused over_budget turns_spent ended_short failed cancelled interrupted not_started)

  @doc "Every word `last_run.ended` may be."
  @spec endings() :: [String.t()]
  def endings, do: @endings

  @doc "Where the table is: `schedules.json` beside `sessions/` in the state directory."
  @spec path(Path.t() | nil) :: Path.t()
  def path(state_dir \\ nil), do: Path.join(Paths.state_dir(state_dir), "schedules.json")

  @doc "Every schedule, by name."
  @spec list(keyword()) :: [schedule()]
  def list(opts \\ []), do: opts |> read() |> Enum.sort_by(& &1["name"])

  @doc "One schedule by name, or `nil`."
  @spec get(String.t(), keyword()) :: schedule() | nil
  def get(name, opts \\ []), do: Enum.find(read(opts), &(&1["name"] == name))

  @doc """
  Put a schedule from what a person sent: a new name makes one, switched on; a name there
  is edits it with what was sent, the rest as it was, its switch and its record kept.
  `{:ok, schedule, created?}`, or `{:error, field, sentence}` naming what is wrong and
  writing nothing.
  """
  @spec put(map(), keyword()) :: {:ok, schedule(), boolean()} | {:error, String.t(), String.t()}
  def put(fields, opts \\ []) when is_map(fields) do
    locked(opts, &put_into(&1, fields, opts))
  end

  defp put_into(schedules, fields, opts) do
    with {:ok, name} <- name(fields["name"]),
         before = Enum.find(schedules, &(&1["name"] == name)),
         {:ok, schedule} <- checked(fields, before) do
      schedule =
        Map.merge(schedule, %{
          "name" => name,
          "enabled" => if(before, do: before["enabled"], else: true),
          "created_at" => (before && before["created_at"]) || now_iso(opts),
          "last_run" => before && before["last_run"],
          "last_skip" => before && before["last_skip"]
        })

      {:write, [schedule | Enum.reject(schedules, &(&1["name"] == name))],
       {:ok, schedule, before == nil}}
    else
      {:error, field, sentence} -> {:keep, {:error, field, sentence}}
    end
  end

  @doc "Switch one on or off: `{:ok, schedule}`, or `{:error, :not_found}`."
  @spec set_enabled(String.t(), boolean(), keyword()) :: {:ok, schedule()} | {:error, :not_found}
  def set_enabled(name, on?, opts \\ []) when is_boolean(on?),
    do: change(name, opts, &Map.put(&1, "enabled", on?))

  @doc "Take one away, its runs' sessions staying: `:ok`, or `{:error, :not_found}`."
  @spec remove(String.t(), keyword()) :: :ok | {:error, :not_found}
  def remove(name, opts \\ []) do
    locked(opts, fn schedules ->
      case Enum.split_with(schedules, &(&1["name"] == name)) do
        {[], _rest} -> {:keep, {:error, :not_found}}
        {_gone, rest} -> {:write, rest, :ok}
      end
    end)
  end

  @doc """
  Write how a run stands, `{at, session_id, ended, detail}`, as the schedule's `last_run`,
  and clear its `last_skip`: a run started since. A schedule removed meanwhile is left gone.
  """
  @spec record(String.t(), map(), keyword()) :: {:ok, schedule()} | {:error, :not_found}
  def record(name, run, opts \\ []) when is_map(run),
    do: change(name, opts, &Map.merge(&1, %{"last_run" => run, "last_skip" => nil}))

  @doc """
  Write the end of one run, only where it is still the schedule's last: a later run's
  record is not written over by an earlier one's end.
  """
  @spec ended(String.t(), String.t(), map(), keyword()) ::
          {:ok, schedule()} | {:error, :not_found}
  def ended(name, session_id, changes, opts \\ []) do
    change(name, opts, fn schedule ->
      case schedule["last_run"] do
        %{"session_id" => ^session_id} = run ->
          Map.put(schedule, "last_run", Map.merge(run, changes))

        _other ->
          schedule
      end
    end)
  end

  @doc "Write a firing that started nothing, `{at, reason}`, as the schedule's `last_skip`."
  @spec skipped(String.t(), map(), keyword()) :: {:ok, schedule()} | {:error, :not_found}
  def skipped(name, skip, opts \\ []) when is_map(skip),
    do: change(name, opts, &Map.put(&1, "last_skip", skip))

  @doc "The minute a schedule fires next after `now`, as ISO 8601 UTC, or `nil`."
  @spec next_at(schedule(), DateTime.t()) :: String.t() | nil
  def next_at(%{"cron" => cron}, %DateTime{} = now) do
    with {:ok, parsed} <- Cron.parse(cron),
         %DateTime{} = at <- Cron.next(parsed, now) do
      DateTime.to_iso8601(at)
    else
      _ -> nil
    end
  end

  @doc """
  The rules a run takes unasked, as the session's own layer of per-tool rules, named for the
  schedule: beside every file's and never instead, so an `ask` or a `deny` of the same tool
  in the person's or the project's file still holds over it.
  """
  @spec rules(schedule()) :: [Permissions.rule()]
  def rules(%{"name" => name, "allow" => [_ | _] = allow}),
    do: Permissions.from(%{"allow" => allow}, :schedule, name)

  def rules(_schedule), do: []

  # -- checks --------------------------------------------------------------------

  defp name(name) when is_binary(name) do
    if Regex.match?(@name, name),
      do: {:ok, name},
      else:
        {:error, "name",
         "#{inspect(name)} is not a schedule's name: lower-case letters, digits and hyphens, " <>
           "starting and ending with a letter or a digit, at most 64"}
  end

  defp name(_none), do: {:error, "name", "a schedule needs a name"}

  # What was sent over what was there: an edit sends what changes.
  defp checked(fields, before) do
    given = fn key, default ->
      if Map.has_key?(fields, key), do: fields[key], else: (before || %{})[key] || default
    end

    with {:ok, cron} <- cron(given.("cron", nil)),
         {:ok, workspace} <- workspace(given.("workspace", nil)),
         {:ok, prompt} <- prompt(given.("prompt", nil)),
         {:ok, agent} <- agent(given.("agent", nil)),
         {:ok, allow} <- allow(given.("allow", [])),
         {:ok, budget} <- budget(given.("budget_micros", @default_budget)),
         {:ok, turns} <- turns(given.("max_turns", Allowance.max_turns())) do
      {:ok,
       %{
         "cron" => cron,
         "workspace" => workspace,
         "prompt" => prompt,
         "agent" => agent,
         "allow" => allow,
         "budget_micros" => budget,
         "max_turns" => turns
       }}
    end
  end

  defp cron(cron) when is_binary(cron) do
    cron = cron |> String.split(~r/\s+/, trim: true) |> Enum.join(" ")

    case Cron.parse(cron) do
      {:ok, _parsed} ->
        {:ok, cron}

      {:error, reason} ->
        {:error, "cron", "#{inspect(cron)} is not a schedule: #{reason} (five fields, UTC)"}
    end
  end

  defp cron(_none),
    do: {:error, "cron", "a schedule needs a cron: five fields, UTC, such as 0 7 * * 1-5"}

  defp workspace(path) when is_binary(path) and path != "" do
    expanded = Path.expand(path)

    cond do
      Path.type(path) != :absolute ->
        {:error, "workspace", "#{path} is not an absolute path"}

      File.dir?(expanded) ->
        {:ok, expanded}

      true ->
        {:error, "workspace", "#{Paths.display(expanded)} is not a directory on this computer"}
    end
  end

  defp workspace(_none),
    do: {:error, "workspace", "a schedule needs the directory its runs work in"}

  defp prompt(prompt) when is_binary(prompt) do
    cond do
      String.trim(prompt) == "" -> {:error, "prompt", "a schedule needs what each run is asked"}
      byte_size(prompt) > @max_prompt -> {:error, "prompt", "the prompt is over 64 KiB"}
      true -> {:ok, prompt}
    end
  end

  defp prompt(_none), do: {:error, "prompt", "a schedule needs what each run is asked"}

  defp agent(nil), do: {:ok, nil}
  defp agent(""), do: {:ok, nil}
  defp agent(agent) when is_binary(agent), do: {:ok, String.trim(agent)}
  defp agent(_other), do: {:error, "agent", "an agent is named by a string"}

  defp allow(nil), do: {:ok, []}

  defp allow(rules) when is_list(rules) do
    rules =
      rules
      |> Enum.map(&if(is_binary(&1), do: String.trim(&1), else: &1))
      |> Enum.reject(&(&1 == ""))

    cond do
      length(rules) > @max_rules ->
        {:error, "allow", "at most #{@max_rules} rules, not #{length(rules)}"}

      bad = Enum.find_value(rules, &rule_error/1) ->
        {:error, "allow", bad}

      true ->
        {:ok, Enum.uniq(rules)}
    end
  end

  defp allow(_other),
    do: {:error, "allow", "allow is a list of rules, such as shell(git), web_fetch"}

  defp rule_error(text) do
    case PermissionRule.parse(text) do
      {:ok, _rule} -> nil
      {:error, reason} -> reason
    end
  end

  defp budget(micros) when is_integer(micros) and micros > 0 and micros <= @max_budget,
    do: {:ok, micros}

  defp budget(_other),
    do:
      {:error, "budget_micros",
       "a run's budget is a whole number of micros, above 0 and at most 50 000 000 ($50.00)"}

  defp turns(turns) when is_integer(turns) and turns > 0 and turns <= @max_turns, do: {:ok, turns}

  defp turns(_other),
    do: {:error, "max_turns", "a run's turns are a whole number from 1 to #{@max_turns}"}

  # -- the file -------------------------------------------------------------------

  defp change(name, opts, fun) do
    locked(opts, &replace(&1, name, fun))
  end

  defp replace(schedules, name, fun) do
    case Enum.find(schedules, &(&1["name"] == name)) do
      nil ->
        {:keep, {:error, :not_found}}

      schedule ->
        changed = fun.(schedule)

        {:write, Enum.map(schedules, &if(&1["name"] == name, do: changed, else: &1)),
         {:ok, changed}}
    end
  end

  # One writer at a time on this node, from its read to its write.
  defp locked(opts, fun) do
    path = path(opts[:state_dir])

    :global.trans({__MODULE__, path}, fn ->
      case fun.(read_file(path)) do
        {:keep, answer} ->
          answer

        {:write, schedules, answer} ->
          write(path, schedules)
          answer
      end
    end)
  end

  defp write(path, schedules) do
    json =
      Jason.encode_to_iodata!(%{"schedules" => Enum.sort_by(schedules, & &1["name"])},
        pretty: true
      )

    case Paths.write_atomic(path, json) do
      :ok -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "write", path: path
    end
  end

  defp read(opts), do: read_file(path(opts[:state_dir]))

  defp read_file(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"schedules" => schedules}} when is_list(schedules) <- Jason.decode(text) do
      Enum.filter(schedules, &is_map/1)
    else
      {:error, :enoent} ->
        []

      other ->
        Logger.error(
          "troupe: the schedules in #{Paths.display(path)} cannot be read: #{inspect(other)}"
        )

        []
    end
  end

  defp now_iso(opts) do
    case opts[:now] do
      %DateTime{} = at -> DateTime.to_iso8601(at)
      _ -> DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    end
  end
end
