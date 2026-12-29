defmodule Troupe.Session.Proposals.TriggerRule do
  @moduledoc """
  When to offer a trigger that reruns what a session published (#1208), by rule and with no
  model call: a fold of the session's log, and at the root's rest the draft or `nil`.

  It proposes where, in the turn that just ended, a `publish_artifact` completed with an
  artifact, and earlier in the session at least one call read live data: `web_fetch`, an MCP
  server's tool, or a shell command from a short list (`curl`, `psql`, `gh`, `kubectl get`
  and the like, `live_commands/0`). Never in a session something other than a person
  started (an `origin` that is not a user's, or a `trigger_fired`), which already recurs.

  The draft is what a yes makes, as the owner may edit it:

    * the schedule from the person's own words in the turn ("every Monday", "daily",
      "weekdays", "monthly"), else every Monday at 06:00 UTC, in five-field cron;
    * the prompt: the person's instructions that led to the publish, the steps that made
      the report (the reads, the files written and the commands that succeeded, in order),
      and the line that publishes the result as the next version of the same artifact,
      with its audience, so the run's publish needs nobody to choose one;
    * the session's profile, agent and visibility; `review: required`; the owner told of
      each run; a modest budget; `approvals: deny`, with what the steps need allowed
      (`terms.allow`, per-tool rules), `publish_artifact` first, so a run does not stop at
      the publish it exists for;
    * the commands the steps ran and how many steps did not fit.

  The steps are those of the turn that published, and of earlier turns back to the nearest
  that read live data, from the first read on. A line a rule cannot cover (a substitution, a
  here-document) is marked in the prompt, and the run may save it under `rerun/` and run
  that file.

  The same draft is what the person asks the agent for (`requested/4`, the tool
  `propose_rerun`): any artifact the session published, on the schedule they named, with
  their instruction where they gave one; a report built from no live read is theirs to put
  on a schedule too, since they asked.

  Pure: `fold/2` takes durable events oldest first, `draft/1` answers at a rest, `rested/1`
  starts the next turn.
  """

  alias Troupe.Config.Permissions
  alias Troupe.Protocol.{Event, Text, Words}

  # Commands whose output is somebody else's live data, as the line starts.
  @live_commands [
    "curl",
    "wget",
    "psql",
    "sqlite3",
    "mysql",
    "gh",
    "kubectl get",
    "az",
    "aws",
    "bq"
  ]

  @default_cron "0 6 * * 1"
  @budget_micros 1_000_000
  @max_instruction_bytes 4_000
  @max_steps 400
  @max_reads 8
  @max_chosen 20
  @max_rules 16
  @max_step_bytes 24_000
  @max_line_bytes 4_000
  @max_args_bytes 500
  @max_commands 40
  @max_command_bytes 200

  # A line whose every command only looks makes nothing of a report, unless it redirects.
  @look_only ~w(ls cat head tail pwd grep rg find wc which echo stat file tree)

  @days %{
    "sunday" => 0,
    "monday" => 1,
    "tuesday" => 2,
    "wednesday" => 3,
    "thursday" => 4,
    "friday" => 5,
    "saturday" => 6
  }

  defstruct origin: nil,
            triggered: false,
            profile: nil,
            agent: nil,
            visibility: nil,
            owner: nil,
            started: %{},
            # Which turn this is, and how many steps and publishes have been seen: the
            # order a publish is placed in among the steps.
            turn: 0,
            n: 0,
            # The steps that read, wrote or ran, oldest first, each `%{n, turn, kind, tool,
            # text, rules, commands, script?}`; the last #{@max_steps}.
            steps: [],
            # The first thing the person said in each turn.
            said: %{},
            # Every artifact the session published, by id: the latest publish of each.
            published: %{},
            # This turn's: what the person said, and the publish it ended with.
            words: [],
            publish: nil

  @type t :: %__MODULE__{}

  @doc "The shell commands that count as a read of live data, as a command line starts."
  @spec live_commands() :: [String.t()]
  def live_commands, do: @live_commands

  @doc "The budget of one run a draft proposes, in micros."
  @spec budget_micros() :: pos_integer()
  def budget_micros, do: @budget_micros

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Fold one durable event."
  @spec fold(t(), Event.t()) :: t()
  def fold(%__MODULE__{} = s, %Event{ephemeral?: true}), do: s

  def fold(s, %Event{type: "session_created", data: data}) do
    %{
      s
      | origin: data["origin"],
        profile: data["profile"],
        visibility: data["visibility"],
        owner: data["owner"]
    }
  end

  def fold(s, %Event{type: "trigger_fired"}), do: %{s | triggered: true}

  def fold(s, %Event{type: "session_visibility_changed", data: data}),
    do: %{s | visibility: data["visibility"]}

  def fold(s, %Event{type: "agent_started", agent: ["root"], data: data}),
    do: %{s | agent: data["profile"] || s.agent}

  def fold(s, %Event{type: "profile_switched", agent: ["root"], data: data}),
    do: %{s | agent: data["to"] || s.agent}

  def fold(s, %Event{type: "user_input", agent: ["root"], data: %{"text" => text} = data})
      when is_binary(text) do
    cond do
      data["child_path"] ->
        s

      String.trim(text) == "" ->
        %{s | words: s.words ++ [text]}

      true ->
        %{s | words: s.words ++ [text], said: Map.put_new(s.said, s.turn, String.trim(text))}
    end
  end

  def fold(s, %Event{type: "tool_call_started", data: %{"call_id" => id, "name" => name} = data}),
    do: %{s | started: Map.put(s.started, id, %{name: name, args: data["args"] || %{}})}

  # The audience the person chose at the approval is the one the call ran with.
  def fold(s, %Event{
        type: "approval_decided",
        data: %{"call_id" => id, "tool" => "publish_artifact"} = data
      }) do
    case {s.started[id], data["visibility"]} do
      {%{args: args} = call, visibility} when is_binary(visibility) ->
        %{
          s
          | started:
              Map.put(s.started, id, %{call | args: Map.put(args, "visibility", visibility)})
        }

      _ ->
        s
    end
  end

  def fold(s, %Event{type: "tool_call_completed", data: %{"call_id" => id, "ok" => true} = data}) do
    {call, started} = Map.pop(s.started, id)
    s = %{s | started: started}

    case call do
      %{name: "publish_artifact", args: args} ->
        case data["artifact"] do
          %{"id" => artifact_id} = artifact when is_binary(artifact_id) ->
            publish = %{artifact: artifact, args: args, turn: s.turn, n: s.n + 1}

            %{
              s
              | n: s.n + 1,
                publish: publish,
                published: Map.put(s.published, artifact_id, publish)
            }

          _none ->
            s
        end

      %{name: name, args: args} ->
        case step(name, args, data) do
          nil ->
            s

          step ->
            step = Map.merge(step, %{n: s.n + 1, turn: s.turn})
            %{s | n: s.n + 1, steps: Enum.take(s.steps ++ [step], -@max_steps)}
        end

      nil ->
        s
    end
  end

  def fold(s, %Event{type: "tool_call_completed", data: %{"call_id" => id}}),
    do: %{s | started: Map.delete(s.started, id)}

  def fold(s, %Event{}), do: s

  @doc "The turn is over: what it said and published is no longer this turn's."
  @spec rested(t()) :: t()
  def rested(%__MODULE__{} = s), do: %{s | words: [], publish: nil, turn: s.turn + 1}

  @doc """
  The proposal the turn that just ended earns, without its `id`: `kind`, `key`, `title`,
  `why`, `draft`; or `nil`.
  """
  @spec draft(t()) :: map() | nil
  def draft(%__MODULE__{publish: nil}), do: nil
  def draft(%__MODULE__{triggered: true}), do: nil

  def draft(%__MODULE__{publish: publish, words: words} = s) do
    window = window(s, publish)

    if window.reads != [] and person_started?(s) do
      propose(
        s,
        publish,
        schedule(Enum.join(words, "\n")),
        instruction(window.said),
        why(window.reads),
        window
      )
    end
  end

  @doc """
  The proposal the person asked the agent for: a rerun of `artifact_id`, one this session
  published, on `schedule` (their words, as `read_schedule/1` reads them, or five-field cron
  in UTC), with `instruction` as the run's where given, else what they said in the turn that
  published it. `{:ok, proposal}` without its `id`, or `{:error, sentence}`.
  """
  @spec requested(t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def requested(%__MODULE__{} = s, artifact_id, schedule, instruction) do
    with :ok <- person_started(s),
         {:ok, publish} <- published(s, artifact_id),
         {:ok, schedule} <- read_schedule(schedule) do
      window = window(s, publish)

      instruction =
        case instruction do
          text when is_binary(text) and text != "" -> instruction([text])
          _none -> instruction(window.said)
        end

      why =
        if window.reads == [],
          do: "Asked for in this session.",
          else: "Asked for in this session. " <> why(window.reads)

      {:ok, propose(s, publish, schedule, instruction, why, window)}
    end
  end

  @doc "The ids of the artifacts this session published, sorted."
  @spec published_ids(t()) :: [String.t()]
  def published_ids(%__MODULE__{published: published}), do: published |> Map.keys() |> Enum.sort()

  @doc "Whether a person started the session, which nothing reruns already."
  @spec person_started?(t()) :: boolean()
  def person_started?(%__MODULE__{triggered: true}), do: false
  def person_started?(%__MODULE__{origin: origin}), do: started_by_a_person?(origin)

  defp person_started(s) do
    if person_started?(s),
      do: :ok,
      else: {:error, "a session something other than a person started already recurs"}
  end

  defp published(s, artifact_id) do
    case s.published[artifact_id] do
      %{} = publish ->
        {:ok, publish}

      nil ->
        made =
          case published_ids(s) do
            [] -> "it has published none yet"
            ids -> "it published #{Words.and_list(Enum.map(ids, &"`#{&1}`"))}"
          end

        {:error,
         "only an artifact this session published can be put on a schedule from here, and " <>
           "#{inspect(artifact_id)} is not one: #{made}"}
    end
  end

  defp started_by_a_person?(nil), do: true
  defp started_by_a_person?(%{"kind" => "user"}), do: true
  defp started_by_a_person?(_other), do: false

  defp propose(s, %{artifact: artifact, args: args}, {cron, schedule}, instruction, why, window) do
    title = args["title"] || artifact["title"] || artifact["id"]
    visibility = args["visibility"]

    %{
      "kind" => "trigger",
      "key" => "artifact:" <> artifact["id"],
      "title" => "Rerun this report #{schedule}?",
      "why" => why,
      "draft" => %{
        "name" => name(title),
        "schedule" => schedule,
        "source" => %{"kind" => "schedule", "cron" => cron, "tz" => "UTC"},
        "prompt_template" => prompt(window.steps, instruction, artifact, title),
        "profile" => s.profile,
        "agent" => s.agent,
        "visibility" => if(s.visibility == "team", do: "team", else: "private"),
        "review" => "required",
        "notify" => Enum.reject([s.owner], &is_nil/1),
        "terms" => %{
          "budget_micros" => @budget_micros,
          "approvals" => "deny",
          "allow" => allow(window.steps)
        },
        "commands" => commands_of(window.steps),
        "left_out" => window.left_out,
        "artifact" =>
          %{
            "id" => artifact["id"],
            "title" => title,
            "version" => artifact["version"],
            "url" => artifact["url"]
          }
          |> Map.merge(
            if(artifact["owner_team"], do: %{"owner_team" => artifact["owner_team"]}, else: %{})
          )
          |> Map.merge(if(is_binary(visibility), do: %{"visibility" => visibility}, else: %{}))
      }
    }
  end

  # -- the steps -------------------------------------------------------------------

  # A call that completed as asked, as a step, or `nil` where a run has no use for it.
  defp step("web_fetch", args, _data) do
    text =
      case args["url"] do
        url when is_binary(url) -> "Fetch #{url}"
        _none -> "Fetch a page"
      end

    %{kind: :read, tool: "web_fetch", text: text, rules: ["web_fetch"]}
  end

  defp step("mcp." <> name, args, data) do
    # Only a call that saved names the argument as its own: a server's of that name is
    # shown with the rest.
    saved = data["saved"]
    path = saved && is_binary(saved["path"]) && workspace_path(saved["path"])
    shown = if saved, do: Map.delete(args, "save_answer_to"), else: args

    with_args =
      if shown == %{},
        do: "",
        else: " with " <> Text.cut(Jason.encode!(shown), @max_args_bytes)

    step = %{
      kind: :read,
      tool: "mcp",
      text: "Call the MCP tool #{name}#{with_args}",
      rules: ["mcp(#{name})"]
    }

    if path,
      do: %{
        step
        | text: step.text <> ", saving its answer to #{path} (save_answer_to)",
          rules: step.rules ++ ["write_file(#{path})"]
      },
      else: step
  end

  defp step("shell", %{"command" => command}, data) when is_binary(command) do
    if data["timed_out"] != true and Map.get(data, "exit_status", 0) == 0,
      do: shell_step(command)
  end

  defp step(name, %{"path" => path}, _data)
       when name in ["write_file", "edit_file"] and is_binary(path) do
    case workspace_path(path) do
      nil ->
        nil

      path ->
        verb = if name == "write_file", do: "Write", else: "Edit"
        %{kind: :file, tool: name, text: "#{verb} #{path}", rules: ["#{name}(#{path})"]}
    end
  end

  defp step(_name, _args, _data), do: nil

  defp shell_step(line) do
    {commands, complex?} = Permissions.commands(line)
    live = Enum.any?(commands, &live_prefix/1)

    cond do
      commands == [] ->
        nil

      not live and not String.contains?(line, ">") and
          Enum.all?(commands, &(program(&1) in @look_only)) ->
        nil

      true ->
        {rules, script?} = rules_of(commands, complex? or String.contains?(line, "<<"))

        %{
          kind: if(live, do: :read, else: :command),
          tool: "shell",
          text: run_text(line, script?),
          rules: rules,
          script?: script?,
          commands: commands
        }
    end
  end

  # One rule for each command of the line, or, where no rule can cover it, the program of
  # its first command and the folder the run saves the line's script in.
  defp rules_of(commands, script?) do
    programs = Enum.map(commands, &rule_of/1)

    if script? or Enum.any?(programs, &is_nil/1) do
      first = Enum.reject([hd(programs)], &is_nil/1)
      {Enum.uniq(first ++ ["write_file(rerun/**)"]), true}
    else
      {Enum.uniq(programs), false}
    end
  end

  # A command that starts with a live entry keeps it, so `kubectl get` stays narrower
  # than `kubectl`.
  defp rule_of(command) do
    if live = live_prefix(command), do: "shell(#{live})", else: program_rule(command)
  end

  # A rule is matched against the line as written, so a quoted program's rule keeps its
  # quotes: without them it would cover nothing.
  defp program_rule(command) do
    name = program(command)

    if name == "" or String.contains?(name, ["*", "(", ")"]),
      do: nil,
      else: "shell(#{word(command)})"
  end

  defp live_prefix(command),
    do: Enum.find(@live_commands, &(command == &1 or String.starts_with?(command, &1 <> " ")))

  defp word(command), do: command |> String.split(" ", parts: 2) |> hd()

  # The first word of a command, its surrounding quotes removed.
  defp program(command),
    do: command |> word() |> String.trim("\"") |> String.trim("'")

  defp run_text(line, script?) do
    line =
      if byte_size(line) > @max_line_bytes,
        do: Text.cut(line, @max_line_bytes) <> " (cut here)",
        else: line

    mark = if script?, do: " (script)", else: ""

    if String.contains?(line, ["\n", "`"]) do
      fence = fence(line)
      "Run\n#{fence}\n#{line}\n#{fence}" <> if(script?, do: "\n(script)", else: "")
    else
      "Run `#{line}`" <> mark
    end
  end

  # Longer than any run of backticks inside it.
  defp fence(line) do
    longest =
      ~r/`+/
      |> Regex.scan(line)
      |> Enum.map(fn [run] -> byte_size(run) end)
      |> Enum.max(fn -> 0 end)

    String.duplicate("`", max(3, longest + 1))
  end

  # A workspace file as a rule names it, or `nil` for one on another mount or one a rule
  # cannot name.
  defp workspace_path(path) do
    path = path |> String.replace("\\", "/") |> String.replace_prefix("session:/", "")

    cond do
      path == "" -> nil
      String.starts_with?(path, ["team:", "org:", "skills:", "scratch:", "/"]) -> nil
      Regex.match?(~r/\A[A-Za-z]:/, path) -> nil
      String.contains?(path, ["..", "(", ")", "*", "?"]) -> nil
      true -> path
    end
  end

  # -- the window ------------------------------------------------------------------

  # What led to a publish: the steps of its turn and of earlier turns back to the nearest
  # that read live data, from the first read on; the last of two identical ones; and at
  # most #{@max_chosen} of them, the reads first and the rest from the publish backwards.
  defp window(s, publish) do
    before = Enum.filter(s.steps, &(&1.n < publish.n and &1.turn <= publish.turn))
    {from, steps} = reach(before, publish.turn)

    steps = steps |> from_first_read() |> latest_of_each()

    chosen = choose(steps)
    said = for turn <- from..publish.turn, text = s.said[turn], do: text

    %{
      steps: chosen,
      reads: Enum.filter(chosen, &(&1.kind == :read)),
      left_out: length(steps) - length(chosen),
      said: said
    }
  end

  # The publish's turn, and earlier ones put in front while none holds a read. With no read
  # before the publish at all, its turn alone.
  defp reach(before, turn) do
    own = Enum.filter(before, &(&1.turn == turn))

    case before |> Enum.filter(&(&1.kind == :read)) |> List.last() do
      nil -> {turn, own}
      %{turn: from} -> {from, Enum.filter(before, &(&1.turn >= from))}
    end
  end

  # What was done before the first read fed nothing. A turn with no read is kept whole.
  defp from_first_read(steps) do
    case Enum.drop_while(steps, &(&1.kind != :read)) do
      [] -> steps
      from -> from
    end
  end

  defp latest_of_each(steps),
    do: steps |> Enum.reverse() |> Enum.uniq_by(&{&1.text, &1.rules}) |> Enum.reverse()

  defp choose(steps) do
    newest = Enum.reverse(steps)
    reads = newest |> Enum.filter(&(&1.kind == :read)) |> Enum.take(@max_reads)
    rest = Enum.filter(newest, &(&1.kind != :read))

    {chosen, _rules, _bytes} =
      Enum.reduce(reads ++ rest, {[], MapSet.new(["publish_artifact"]), 0}, fn step,
                                                                             {chosen, rules, bytes} =
                                                                               taken ->
        with_step = Enum.reduce(step.rules, rules, &MapSet.put(&2, &1))
        size = bytes + byte_size(step.text)

        if length(chosen) < @max_chosen and MapSet.size(with_step) <= @max_rules and
             size <= @max_step_bytes,
           do: {[step | chosen], with_step, size},
           else: taken
      end)

    Enum.sort_by(chosen, & &1.n)
  end

  # The rules a run needs to do the same unasked: the publish, then each step's.
  defp allow(steps), do: Enum.uniq(["publish_artifact" | Enum.flat_map(steps, & &1.rules)])

  defp commands_of(steps) do
    steps
    |> Enum.flat_map(&Map.get(&1, :commands, []))
    |> Enum.map(&Text.cut(&1, @max_command_bytes))
    |> Enum.uniq()
    |> Enum.take(@max_commands)
  end

  defp why(reads) do
    counts =
      reads
      |> Enum.group_by(& &1.tool)
      |> Enum.sort_by(fn {tool, _} -> Enum.find_index(~w(web_fetch mcp shell), &(&1 == tool)) end)
      |> Enum.map(fn
        {"web_fetch", list} ->
          Words.count(length(list), "page fetched", "pages fetched")

        {"mcp", list} ->
          Words.count(length(list), "MCP tool", "MCP tools")

        {"shell", list} ->
          Words.count(length(list), "query from the shell", "queries from the shell")
      end)

    "It was built from live data (#{Words.and_list(counts)}), which a rerun reads again."
  end

  # -- the schedule ---------------------------------------------------------------

  @doc """
  The schedule a person's words ask for: `{cron, words}`, the cron in five fields at 06:00
  UTC, the words as a question ends ("every week"). Weekly on Monday where they say none.
  """
  @spec schedule(String.t()) :: {String.t(), String.t()}
  def schedule(text) when is_binary(text) do
    said = String.downcase(text)

    cond do
      said =~ ~r/\b(every|each) ?(week ?day|weekday)s?\b|\bweekdays\b|\bon weekdays\b/ ->
        {"0 6 * * 1-5", "every weekday"}

      day = said_day(said) ->
        {"0 6 * * #{@days[day]}", "every #{String.capitalize(day)}"}

      said =~ ~r/\b(daily|every day|each day|every morning|each morning|every night|nightly)\b/ ->
        {"0 6 * * *", "every day"}

      said =~ ~r/\b(monthly|every month|each month)\b/ ->
        {"0 6 1 * *", "every month"}

      true ->
        {@default_cron, "every week"}
    end
  end

  defp said_day(said) do
    Enum.find(Map.keys(@days), fn day ->
      said =~ ~r/\b(every|each|on) #{day}s?\b|\b#{day}s\b/
    end)
  end

  @doc """
  The schedule a person named when they asked for a rerun: `{:ok, {cron, words}}` from their
  words as `schedule/1` reads them, or from five-field cron (in UTC, said as it is), or
  `{:error, sentence}` where it is neither, rather than a week they did not ask for.
  """
  @spec read_schedule(String.t() | nil) :: {:ok, {String.t(), String.t()}} | {:error, String.t()}
  def read_schedule(text) when is_binary(text) do
    cron = String.trim(text)

    cond do
      cron =~ ~r/^[0-9*\/,\-]+( +[0-9*\/,\-]+){4}$/ ->
        cron = String.replace(cron, ~r/ +/, " ")
        {:ok, {cron, "on the schedule #{cron} (UTC)"}}

      String.downcase(text) =~ ~r/\b(weekly|every week|each week)\b/ ->
        {:ok, {@default_cron, "every week"}}

      (read = schedule(text)) != {@default_cron, "every week"} ->
        {:ok, read}

      true ->
        {:error,
         "the schedule #{inspect(text)} is not one this reads: say every day, every weekday, " <>
           "every Monday (or another day), every week or every month, or give five-field cron in UTC"}
    end
  end

  def read_schedule(_other), do: read_schedule("")

  # -- the prompt -----------------------------------------------------------------

  # The instruction a run starts from: the first thing the person said in each turn that
  # led to the publish, cut to size together.
  defp instruction(said) do
    case Enum.reject(said, &(String.trim(&1) == "")) do
      [] -> nil
      texts -> texts |> Enum.map_join("\n\n", &String.trim/1) |> Text.cut(@max_instruction_bytes)
    end
  end

  # The run republishes by `id` alone: a new version keeps who reads the artifact, and one
  # that named an audience would be refused.
  defp prompt(steps, instruction, artifact, title) do
    Enum.join(
      [
        instruction || "Make the report \"#{title}\" again.",
        workspace(steps),
        if(steps != [], do: "Where a step names a date or a period, use the one this run is for."),
        if(Enum.any?(steps, &Map.get(&1, :script?, false)),
          do:
            "A step marked (script) cannot run as written with nobody there to allow it: save it " <>
              "as a file under rerun/ and run that file."
        ),
        "Publish the result with publish_artifact as the next version of \"#{title}\": `id` " <>
          "`#{artifact["id"]}`, which keeps who reads it, and a `note` naming the date of this run."
      ]
      |> Enum.reject(&is_nil/1),
      "\n\n"
    )
  end

  defp workspace(steps) do
    held =
      "The workspace holds the files as the last published version left them. Make the next " <>
        "version from them."

    if steps == [] do
      held
    else
      numbered =
        steps |> Enum.with_index(1) |> Enum.map_join("\n", fn {step, i} -> "#{i}. #{step.text}" end)

      held <> " These steps made the last one, in order:\n\n" <> numbered
    end
  end

  defp name(title) do
    slug =
      title
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 40)
      |> String.trim("-")

    if slug == "", do: "rerun-report", else: "rerun-" <> slug
  end
end
