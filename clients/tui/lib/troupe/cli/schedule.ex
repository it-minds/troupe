defmodule Troupe.CLI.Schedule do
  @moduledoc """
  `troupe schedule`: the schedules on this computer (root #1282), each a prompt the daemon
  starts a session on at the times its cron says, while the daemon is up.

      troupe schedule list [--json]
      troupe schedule add NAME --cron "0 7 * * 1-5" --prompt "..." [--workspace DIR]
                               [--agent AGENT] [--allow RULE]... [--budget DOLLARS]
                               [--max-turns N]
      troupe schedule on|off|remove|run-now NAME

  `add` puts it, on, in `--workspace` or the directory it is typed in; a name there already
  is changed with what is given. A run takes the `--allow` rules unasked (`shell(git)`,
  `web_fetch`, `mcp(server.tool)`) and every other call that asks is answered no; it stops at
  `--budget` (a dollar a run unless given) and `--max-turns` (40). `run-now` fires one once,
  on or off, to try it. Asked of this machine's daemon, which keeps the table and runs them;
  nothing here calls a plane. A refusal exits 1 with the daemon's sentence.
  """

  alias Troupe.Client.Schedules

  @type say :: (String.t() -> any())

  @usage "usage: troupe schedule list [--json] | add NAME --cron CRON --prompt TEXT [--workspace DIR] " <>
           "[--agent AGENT] [--allow RULE]... [--budget DOLLARS] [--max-turns N] | on|off|remove|run-now NAME"

  @switches [
    json: :boolean,
    cron: :string,
    prompt: :string,
    workspace: :string,
    agent: :string,
    allow: :keep,
    budget: :string,
    max_turns: :integer
  ]

  @doc "What `troupe schedule …` asks, from the words after `schedule`."
  @spec parse([String.t()]) :: {:ok, map()} | {:error, String.t()}
  def parse(argv) do
    case OptionParser.parse(argv, strict: @switches) do
      {opts, words, []} ->
        verb(words, opts)

      {_opts, _words, invalid} ->
        {:error, "unknown option: #{Enum.map_join(invalid, ", ", &elem(&1, 0))}; " <> @usage}
    end
  end

  defp verb(["list"], opts),
    do: only(opts, [:json], %{verb: :list, json: Keyword.get(opts, :json, false)})

  defp verb([], opts), do: verb(["list"], opts)

  defp verb(["add", name], opts) do
    with {:ok, budget} <- budget(opts[:budget]) do
      fields =
        %{
          "name" => name,
          "cron" => opts[:cron],
          "prompt" => opts[:prompt],
          "workspace" => Path.expand(opts[:workspace] || File.cwd!()),
          "agent" => opts[:agent],
          "allow" => Keyword.get_values(opts, :allow),
          "budget_micros" => budget,
          "max_turns" => opts[:max_turns]
        }
        |> Map.reject(fn {_key, value} -> value == nil end)

      cond do
        opts[:cron] == nil ->
          {:error,
           "troupe schedule add #{name} needs --cron: five fields, UTC, such as \"0 7 * * 1-5\""}

        opts[:prompt] == nil ->
          {:error, "troupe schedule add #{name} needs --prompt: what each run is asked"}

        true ->
          {:ok, %{verb: :add, fields: fields}}
      end
    end
  end

  defp verb([word, name], opts) when word in ["on", "off", "remove", "run-now"],
    do: only(opts, [], %{verb: String.to_atom(String.replace(word, "-", "_")), name: name})

  defp verb(_words, _opts), do: {:error, @usage}

  defp only(opts, allowed, asked) do
    case Keyword.keys(opts) -- allowed do
      [] ->
        {:ok, asked}

      extra ->
        {:error,
         "troupe schedule #{asked.verb} takes no #{Enum.map_join(extra, ", ", &"--#{String.replace(to_string(&1), "_", "-")}")}; " <>
           @usage}
    end
  end

  defp budget(nil), do: {:ok, nil}

  defp budget(text) do
    case Float.parse(String.trim_leading(text, "$")) do
      {dollars, ""} when dollars > 0 -> {:ok, round(dollars * 1_000_000)}
      _ -> {:error, "--budget is dollars a run, such as 1.50, not #{inspect(text)}"}
    end
  end

  @doc "Run it; returns the exit status."
  @spec run(map(), say(), Schedules.call() | nil) :: non_neg_integer()
  def run(asked, say \\ &IO.puts/1, call \\ nil)

  def run(%{verb: :list} = asked, say, call) do
    case Schedules.list(call(call)) do
      {:ok, listed} ->
        if asked.json,
          do: say.(Jason.encode!(listed, pretty: true)),
          else: Enum.each(Schedules.lines(listed, DateTime.utc_now()), say)

        0

      {:error, reason} ->
        refuse(say, "could not list the schedules: " <> reason)
    end
  end

  def run(%{verb: :add, fields: fields}, say, call),
    do:
      answer(
        Schedules.put(fields, call(call)),
        say,
        &Schedules.put_line/1,
        "#{fields["name"]} was not put"
      )

  def run(%{verb: verb, name: name}, say, call) when verb in [:on, :off] do
    answer(
      Schedules.set(name, verb == :on, call(call)),
      say,
      fn %{"schedule" => s} -> "#{s["name"]} is #{if s["enabled"], do: "on", else: "off"}" end,
      "#{name} was not switched #{verb}"
    )
  end

  def run(%{verb: :remove, name: name}, say, call),
    do:
      answer(
        Schedules.remove(name, call(call)),
        say,
        fn _ -> "#{name} is removed; its runs' sessions stay" end,
        "#{name} was not removed"
      )

  def run(%{verb: :run_now, name: name}, say, call),
    do:
      answer(Schedules.run_now(name, call(call)), say, &Schedules.run_line/1, "#{name} was not run")

  defp answer({:ok, answer}, say, line, _lead) do
    say.(line.(answer))
    0
  end

  defp answer({:error, reason}, say, _line, lead), do: refuse(say, "#{lead}: #{reason}")

  defp call(nil), do: &Troupe.Client.Daemon.Link.call/2
  defp call(call), do: call

  defp refuse(say, sentence) do
    say.("troupe schedule: " <> sentence)
    1
  end
end
