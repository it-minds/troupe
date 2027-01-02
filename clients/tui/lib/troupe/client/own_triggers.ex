defmodule Troupe.Client.OwnTriggers do
  @moduledoc """
  A person's own triggers in the terminal (root #1235, #1281): the ones a yes of theirs to a
  proposal made, and the ones they put themselves, a prompt of theirs on a schedule, which
  run as their own principal in a team and spend their budget, so are theirs to switch off,
  on again, and remove. `/triggers` lists them, each with whether it is on and when it runs
  next, how its last run went and what a run may spend, a prompt of theirs marked so;
  `/trigger off|on|remove NAME` changes one at the plane, as this person
  (`trigger.own.disable`, `.enable`, `.delete`), and `/trigger run NAME` runs one now
  (`trigger.own.run`, #1490), one ordinary run of it, in the words the web apps' Run now
  says. `/trigger runs NAME` lists its newest ten runs from their records
  (`trigger.own.runs`), the calls Troupe counted apart from what the agent reported. Anybody else's trigger is refused by the plane, saying whose it is.

  `/trigger new` and `/trigger edit NAME` open the trigger's fields as a document in the
  person's editor, the way the TUI edits an agent's definition: a field a line, what each
  run is asked under a line of dashes, the profiles, the agents and what the profile lets a
  run do unasked said in comments beside them. Saved and closed, it is put
  (`trigger.own.put`); left empty, nothing is.
  """

  @typedoc "What `/triggers` and `/trigger` ask."
  @type verb ::
          :list | :new | {:edit, String.t()} | {:off | :on | :remove | :run | :runs, String.t()}

  @typedoc "A form opened in the editor: its document, and the trigger it edits, or `nil`."
  @type form :: %{text: String.t(), editing: map() | nil}

  @usage "/trigger new, /trigger edit NAME, /trigger runs NAME, /trigger run NAME, /trigger off NAME, /trigger on NAME or /trigger remove NAME; /triggers lists yours"

  @doc "What `/trigger` names after the command: `new`, or `edit`, `runs`, `run`, `off`, `on` or `remove` and the trigger."
  @spec parse(String.t()) :: {:ok, verb()} | {:error, String.t()}
  def parse(args) do
    case String.split(String.trim(args), ~r/\s+/, parts: 2) do
      ["new"] ->
        {:ok, :new}

      ["edit", name] when name != "" ->
        {:ok, {:edit, String.trim(name)}}

      [word, name] when word in ["off", "on", "remove", "run", "runs"] and name != "" ->
        verbs = %{"off" => :off, "on" => :on, "remove" => :remove, "run" => :run, "runs" => :runs}
        {:ok, {Map.fetch!(verbs, word), String.trim(name)}}

      _ ->
        {:error, @usage}
    end
  end

  # -- a trigger of the person's own, in the editor ------------------------------------

  @doc """
  The document `/trigger new` or `/trigger edit` opens: the fields of `trigger` (a row
  `trigger.own.list` gives, or `nil` for a new one), with `profiles` (`%{"name",
  "teams", "agents"}`) and `rules`, what the profile in it lets a run do unasked, said in
  comments. A new one starts on the first profile open through a team, every weekday at
  07:00 UTC, $1.00 a run. `servers`, where the plane lists connections, are the servers on
  that profile that act as the person, and make a `connections:` line.
  """
  @spec document(map() | nil, [map()], [String.t()], [map()]) :: String.t()
  def document(trigger, profiles, rules, servers \\ []) do
    first = Enum.find(profiles, &(&1["teams"] != [])) || %{"name" => "", "teams" => []}
    t = trigger || %{}
    profile = t["profile"] || first["name"]
    agents = (Enum.find(profiles, &(&1["name"] == profile)) || %{})["agents"] || []

    open_to =
      Enum.map_join(profiles, ", ", &"#{&1["name"]} (#{Enum.join(&1["teams"], ", ")})")

    head = [
      "# A trigger of your own: a prompt of yours on a schedule. It runs as you, on your",
      "# budget, with nobody there to answer a question, and each run asks you to review it.",
      "# Fill in the fields, write what each run is asked under the line of dashes, then",
      "# save and close. A file left empty makes nothing.",
      "name: #{t["name"] || ""}",
      "team: #{t["team"] || List.first(first["teams"]) || ""}",
      "profile: #{profile}",
      "agent: #{t["agent"] || ""}",
      "cron: #{t["cron"] || "0 7 * * 1-5"}",
      "budget: #{dollars(t["budget_micros"] || 1_000_000)}",
      "allow: #{Enum.join(t["allow"] || [], ", ")}",
      connections_lines(t, servers),
      if(trigger, do: "# name and team stay as they are: this edits #{t["team"]}/#{t["name"]}"),
      "# profiles you may use, with the teams they are open to you through: #{open_to}",
      "# agent: one #{profile} offers (#{Enum.join(agents, ", ")}), or empty for its default",
      "# cron: five fields in UTC, minute hour day-of-month month day-of-week",
      "# budget: dollars, what one run may spend",
      "# allow: what it may do unasked, comma-separated, of what #{profile} allows: " <>
        if(rules == [], do: "nothing", else: Enum.join(rules, ", ")),
      "---"
    ]

    Enum.join(Enum.reject(List.flatten(head), &is_nil/1) ++ [t["prompt"] || ""], "\n") <> "\n"
  end

  # The sentence above the line is the yes saving it gives, so it is read before it is given.
  defp connections_lines(trigger, servers) do
    named = for c <- List.wrap(trigger["connections"]), do: c["server"]

    if servers == [] and named == [] do
      nil
    else
      offered =
        Enum.map_join(servers, ", ", fn s ->
          where = if s["host"], do: " (#{s["host"]})", else: ""
          state = if s["connected"], do: "", else: ", not connected"
          s["server"] <> where <> state
        end)

      [
        "# connections: servers its runs may act as you at. Saving this file is your yes: they",
        "# do so with nobody watching, and only you can open those runs. Empty takes it back.",
        "# on this profile: #{offered}",
        "connections: #{Enum.join(named, ", ")}"
      ]
    end
  end

  @doc """
  What a document left in the editor puts: `{:ok, params}` for `trigger.own.put`, every
  field it has, `:empty` where nothing is left of it but comments, or `{:error, why}`.
  An edit keeps the team and the name it was opened on.
  """
  @spec read(String.t(), map() | nil) :: {:ok, map()} | :empty | {:error, String.t()}
  def read(text, editing) do
    {head, prompt} =
      case String.split(text, ~r/^---[ \t]*\r?$/m, parts: 2) do
        [head, prompt] -> {head, prompt |> String.trim_leading("\n") |> String.trim_trailing()}
        [head] -> {head, ""}
      end

    fields =
      for line <- String.split(head, ~r/\r?\n/),
          not String.starts_with?(String.trim_leading(line), "#"),
          [key, value] <- [String.split(line, ":", parts: 2)],
          into: %{},
          do: {String.trim(key), String.trim(value)}

    if Enum.all?(fields, fn {_key, value} -> value == "" end) and prompt == "",
      do: :empty,
      else: params(fields, prompt, editing)
  end

  defp params(fields, prompt, editing) do
    with {:ok, micros} <- micros(fields["budget"]) do
      {:ok,
       %{
         "team" => (editing && editing["team"]) || fields["team"] || "",
         "name" => (editing && editing["name"]) || fields["name"] || "",
         "profile" => fields["profile"] || "",
         "agent" => blank_nil(fields["agent"]),
         "cron" => fields["cron"] || "",
         "prompt" => prompt,
         "budget_micros" => micros,
         "allow" => rules(fields["allow"])
       }
       |> put_connections(fields["connections"])}
    end
  end

  # No line, no say: the plane keeps what the trigger names.
  defp put_connections(params, nil), do: params
  defp put_connections(params, text), do: Map.put(params, "connections", rules(text))

  defp rules(nil), do: []

  defp rules(text),
    do: text |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp micros(nil), do: {:ok, 1_000_000}

  defp micros(text) do
    case Float.parse(String.trim_leading(text, "$")) do
      {dollars, ""} when dollars > 0 -> {:ok, round(dollars * 1_000_000)}
      _ -> {:error, "budget is dollars above nothing, such as 1.50"}
    end
  end

  defp blank_nil(nil), do: nil
  defp blank_nil(""), do: nil
  defp blank_nil(text), do: text

  defp dollars(micros), do: :erlang.float_to_binary(micros / 1_000_000, decimals: 2)

  @doc "Whether a row is one the person put, which `/trigger edit` opens; a rerun a yes made is not."
  @spec editable?(map()) :: boolean()
  def editable?(t), do: t["kind"] == "own"

  @doc "Why `/trigger edit NAME` opens nothing."
  @spec not_editable(String.t(), map() | nil) :: String.t()
  def not_editable(name, nil),
    do: "no trigger of yours called #{name}; /triggers lists yours, /trigger new makes one"

  def not_editable(_name, t),
    do:
      "#{t["name"]} reruns a report a session of yours published, and is switched off or removed, not edited; /trigger new makes one of your own"

  @doc "What a put answers: the trigger as it now is, made or saved."
  @spec put_done(map(), boolean()) :: String.t()
  def put_done(t, true), do: "made: " <> line(t)
  def put_done(t, false), do: "saved: " <> line(t)

  @doc "Why a put did not go through, in a sentence; a plane from before puts says so."
  @spec put_refused(boolean(), String.t()) :: String.t()
  def put_refused(editing?, why), do: "#{if editing?, do: "not saved", else: "not made"}: #{why}"

  @doc "What a plane from before puts says to one."
  @spec put_not_known() :: String.t()
  def put_not_known,
    do:
      "this plane does not take a trigger of your own yet; a team administrator can make one, on the console's Set up → Triggers"

  @doc "What a document left empty in the editor makes."
  @spec left_empty(boolean()) :: String.t()
  def left_empty(true), do: "nothing saved: the file was left empty"
  def left_empty(false), do: "nothing made: the file was left empty"

  @doc "The method a change is asked as."
  @spec method(:off | :on | :remove) :: String.t()
  def method(:off), do: "trigger.own.disable"
  def method(:on), do: "trigger.own.enable"
  def method(:remove), do: "trigger.own.delete"

  @doc "`/triggers`: one line each, or that there are none."
  @spec list([map()]) :: String.t()
  def list([]),
    do:
      "no triggers of yours: /trigger new puts a prompt of yours on a schedule, and one you turn on with /proposal yes in a session on the platform is listed here"

  def list(triggers) do
    lines = Enum.map(triggers, &("  " <> line(&1)))

    Enum.join(
      [
        "Your triggers; /trigger run NAME runs one now, /trigger off NAME switches one off, " <>
          "/trigger remove NAME removes it, /trigger edit NAME changes a prompt of yours, " <>
          "/trigger new makes one:"
        | lines
      ],
      "\n"
    )
  end

  @doc """
  One trigger in a line: name, team, which of the two kinds it is, its state, its last run
  and what a run may spend.
  """
  @spec line(map()) :: String.t()
  def line(t) do
    "#{t["name"]} in #{t["team"]}#{kind(t)}: #{state(t)}; #{last_run(t["last_run"])}; #{budget(t["budget_micros"])}" <>
      acting(t["connections"])
  end

  defp acting([_ | _] = connections) do
    at =
      Enum.map_join(connections, ", ", fn c ->
        c["server"] <> if c["approved"], do: "", else: " (needs your yes: /trigger edit)"
      end)

    "; acts as you at #{at}"
  end

  defp acting(_none), do: ""

  defp kind(%{"kind" => "own"}), do: ", a prompt of yours"

  # A rerun from before runs carried files says it starts with none; a plane from before
  # that says nothing of it, and nothing is claimed.
  defp kind(%{"starts_from" => nil}), do: ", rerun of a session, starts with no files"
  defp kind(_rerun), do: ", rerun of a session"

  @doc "What a change answers: the trigger as it now is, or that it was removed."
  @spec changed(:off | :on | :remove, map()) :: String.t()
  def changed(:remove, answer),
    do: "#{answer["name"]} of #{answer["team"]} is removed; its runs' sessions stay"

  def changed(_switch, %{"trigger" => t}), do: line(t)

  @doc "Why a change did not go through, in a sentence."
  @spec refused(:off | :on | :remove, String.t()) :: String.t()
  def refused(verb, why) do
    lead = %{off: "not switched off", on: "not switched on", remove: "not removed"}[verb]
    "#{lead}: #{why}"
  end

  @doc """
  What `/trigger run NAME` answers, as the web apps' Run now says it: that it started and its
  session, or, where the run was skipped over a cap, that it did not start and why.
  """
  @spec ran(String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def ran(name, %{"state" => "skipped"} = answer),
    do: {:error, not_run(name, get_in(answer, ["run", "reason"]) || "the plane gave no reason")}

  def ran(name, answer) do
    session = if answer["session_id"], do: ", in session #{answer["session_id"]}", else: ""
    {:ok, "#{name} started#{session}; /triggers shows how its run goes"}
  end

  @doc "Why `/trigger run NAME` started nothing, in a sentence."
  @spec not_run(String.t(), String.t()) :: String.t()
  def not_run(name, why), do: "#{name} did not start: #{why}"

  @doc "What a plane from before `trigger.own.run` says to `/trigger run`."
  @spec run_not_known() :: String.t()
  def run_not_known,
    do:
      "this plane does not run a trigger of yours by hand yet; a team administrator can, on the console's Set up → Triggers"

  @doc "What a plane from before them says to `/triggers` and `/trigger`."
  @spec not_known() :: String.t()
  def not_known,
    do:
      "this plane does not let you change your own triggers yet; a team administrator can, on the console's Set up → Triggers"

  @doc "Why a session on this computer has no triggers to list."
  @spec not_here() :: String.t()
  def not_here,
    do: "your triggers are the platform's: /triggers lists them in a session on the platform"

  defp state(%{"enabled" => false}), do: "off"

  defp state(t) do
    every = if t["cron"], do: "on, cron #{t["cron"]} (UTC)", else: "on"
    if t["next_run_at"], do: "#{every}, next #{utc(t["next_run_at"])}", else: every
  end

  @runs %{
    "created" => "starting",
    "running" => "running",
    "waiting" => "waiting for room",
    "done" => "finished",
    "failed" => "failed",
    "skipped" => "skipped"
  }

  defp last_run(nil), do: "not run yet"

  defp last_run(run) do
    how = Map.get(@runs, run["state"], run["state"])

    why =
      if run["state"] in ["skipped", "failed"] and run["reason"],
        do: ", #{run["reason"]}",
        else: ""

    "last ran #{utc(run["fired_at"])}: #{how}#{problems(run)}#{why}"
  end

  @doc "The newest runs of one trigger, as `trigger.own.runs` answers them."
  @spec runs(String.t(), [map()]) :: String.t()
  def runs(name, []), do: "#{name} has not run yet"

  def runs(name, runs) do
    Enum.join(["#{name}'s runs, newest first:" | Enum.flat_map(runs, &run_lines/1)], "\n")
  end

  defp run_lines(run) do
    head = "  #{utc(run["fired_at"])}: #{ended(run)}#{problems(run)}#{why(run)}"

    did =
      case actions(run["actions"] || []) do
        [] -> []
        lines -> ["    what it did, counted by Troupe: #{Enum.join(lines, " | ")}"]
      end

    case run["finish"] do
      %{"summary" => summary} when is_binary(summary) and summary != "" ->
        reported = String.replace(summary, "\n", "\n      ")
        [head | did] ++ ["    the agent reported: #{reported}"]

      _none ->
        [head | did]
    end
  end

  @outcomes %{
    "done" => "finished",
    "failed" => "failed",
    "stopped" => "stopped",
    "interrupted" => "interrupted"
  }

  defp ended(%{"outcome" => outcome}) when is_binary(outcome),
    do: Map.get(@outcomes, outcome, outcome)

  defp ended(run), do: Map.get(@runs, run["state"], run["state"])

  defp why(%{"reason" => reason} = run) when is_binary(reason) do
    if run["outcome"] || run["state"] in ["skipped", "failed"], do: ": #{reason}", else: ""
  end

  defp why(_run), do: ""

  defp problems(%{"problems" => n}) when is_integer(n) and n > 0,
    do: ", #{n} failed #{if n == 1, do: "call", else: "calls"}"

  defp problems(_run), do: ""

  # One piece a server, as the web apps list them: `mail: send 7 done, 1 failed; search 1 done`.
  defp actions(rows) do
    rows
    |> Enum.map(&{&1["server"] || if(&1["tool"] == "*", do: "others", else: "built-in"), &1})
    |> Enum.reduce([], fn {server, row}, acc ->
      case List.keytake(acc, server, 0) do
        {{_, tools}, _} -> List.keyreplace(acc, server, 0, {server, tools ++ [tool(row)]})
        nil -> acc ++ [{server, [tool(row)]}]
      end
    end)
    |> Enum.map(fn {server, tools} -> "#{server}: #{Enum.join(tools, "; ")}" end)
  end

  defp tool(row) do
    how =
      for {key, word} <- [
            {"ok", "done"},
            {"failed", "failed"},
            {"refused", "refused"},
            {"stopped", "stopped"}
          ],
          is_integer(row[key]) and row[key] > 0,
          do: "#{row[key]} #{word}"

    name = if row["tool"] == "*", do: "further tools", else: row["tool"]
    "#{name} #{Enum.join(how, ", ")}"
  end

  defp budget(micros) when is_integer(micros),
    do: "up to $#{:erlang.float_to_binary(micros / 1_000_000, decimals: 2)} a run, as you"

  defp budget(_micros), do: "as you"

  defp utc(iso) do
    case DateTime.from_iso8601(iso || "") do
      {:ok, at, _offset} -> Calendar.strftime(at, "%a %-d %b %H:%M UTC")
      _ -> iso || "—"
    end
  end
end
