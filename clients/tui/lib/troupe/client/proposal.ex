defmodule Troupe.Client.Proposal do
  @moduledoc """
  What the harness proposes in a session on the platform, in the lines the terminal says
  (root #1208): `proposal_made` as a line naming the question, why, and how to answer it,
  and `proposal_answered` as a line saying what was done. `/proposal` answers the open one:
  `yes` turns it on at the plane as the person, `yes now` also runs it once, `later` and
  `never` tell the session. Only the session's owner answers.
  """

  @typedoc "What `/proposal` asks: what is open, or an answer to it."
  @type verb :: :status | :yes | :yes_now | :later | :never

  @doc "What `/proposal` names after the command: nothing, `yes`, `yes now`, `later` or `never`."
  @spec parse(String.t()) :: {:ok, verb()} | {:error, String.t()}
  def parse(args) do
    case args |> String.split() |> Enum.join(" ") do
      "" ->
        {:ok, :status}

      "yes" ->
        {:ok, :yes}

      "yes now" ->
        {:ok, :yes_now}

      "later" ->
        {:ok, :later}

      "never" ->
        {:ok, :never}

      other ->
        {:error,
         "/proposal yes, /proposal yes now, /proposal later, /proposal never, " <>
           "or /proposal alone: not #{other}"}
    end
  end

  @doc "The line a `proposal_made` is said as."
  @spec made(map()) :: String.t()
  def made(data) do
    ask =
      case data["mode"] do
        "unavailable" ->
          "It cannot run here unattended: #{data["reason"] || "the profile would stop it"}. " <>
            "/proposal later or /proposal never answers it."

        "gitops" ->
          "Triggers here are kept in a repository: /proposal yes gives you the file to commit. " <>
            "/proposal later or /proposal never says no."

        _direct ->
          direct(data["draft"] || %{})
      end

    Enum.join(
      Enum.reject(["Troupe asks: #{data["title"]}", data["why"], ask], &(&1 in [nil, ""])),
      " "
    )
  end

  @doc "What `/proposal` alone says of the open one, or that none is open."
  @spec status(map() | nil) :: String.t()
  def status(nil), do: "nothing is proposed in this session now"
  def status(data), do: made(data)

  @doc "The line a `proposal_answered` is said as, `title` the report's."
  @spec answered(map(), String.t() | nil) :: String.t()
  def answered(%{"decision" => "accepted", "result" => %{"yaml" => _} = result}, title),
    do:
      "#{by(result)}took the Trigger file that would rerun #{quoted(title)}: commit it as " <>
        "#{result["path"] || "a file of the repository"}. It is not on: nothing reruns it until " <>
        "that file is committed and applied."

  def answered(%{"decision" => "accepted"} = data, title) do
    result = data["result"] || %{}

    # The log holds what the yes made, not how it stands since: the line says where to ask.
    {where, stands} =
      if result["team"],
        do:
          {" as the trigger #{result["name"]} of #{result["team"]}",
           " /triggers says whether it is on now."},
        else: {"", ""}

    "#{by(data)}turned on a rerun of #{quoted(title)}#{where}; each run asks to be reviewed.#{stands}"
  end

  def answered(%{"decision" => "later"} = data, title),
    do: "#{by(data)}said not now to rerunning #{quoted(title)}."

  def answered(%{"decision" => "never"} = data, title),
    do: "#{by(data)}said never for rerunning #{quoted(title)}."

  def answered(data, title), do: "#{by(data)}answered the proposal about #{quoted(title)}."

  @doc "The sentence a yes the plane carried out is said in."
  @spec accepted(map()) :: String.t()
  def accepted(%{"yaml" => yaml} = answer),
    do:
      "Commit this as #{answer["path"] || "a file of the repository"}; a team admin names its " <>
        "principal. It is not on: nothing reruns it until this is committed and applied:\n#{yaml}"

  def accepted(answer),
    do:
      "Turned on: the trigger #{answer["name"]} of #{answer["team"]} reruns it as you; " <>
        "/trigger off #{answer["name"]} switches it off, and /triggers lists yours." <>
        ran(answer)

  defp ran(%{"run_error" => why}) when is_binary(why), do: " Its run did not start: #{why}."

  defp ran(%{"run" => %{} = run}) do
    session = if run["session_id"], do: ", in session #{run["session_id"]}", else: ""
    " A first run started#{session}; /triggers shows how it goes."
  end

  defp ran(_answer), do: ""

  @doc "Why a session on this computer has nothing proposed."
  @spec not_here() :: String.t()
  def not_here,
    do: "only a session on the platform proposes a schedule: nothing on this computer runs one"

  # What the card says before the yes, in the web apps' words.
  defp direct(draft) do
    once =
      if draft["starts_from"] == "session",
        do: " /proposal yes now turns it on and runs it once now,",
        else: ""

    Enum.join(
      Enum.reject(
        [
          runs(draft),
          starts(draft),
          may(get_in(draft, ["terms", "allow"]) || []),
          left_out(draft["left_out"])
        ],
        &is_nil/1
      ),
      " "
    ) <> " /proposal yes turns it on,#{once} /proposal later or /proposal never says no."
  end

  defp starts(%{"starts_from" => "session"}),
    do:
      "Each run starts on a copy of the files the last published version left, beginning " <>
        "with this session's as they are now. Anybody who can open a run's session can read " <>
        "them: you, and the team's admins."

  defp starts(_draft), do: nil

  defp may([]), do: nil

  defp may(allow) do
    held = Enum.group_by(allow, &kind_of/1, &argument/1)

    does =
      Enum.concat([
        if(held[:publish], do: ["publish the report"], else: []),
        if(held[:fetch], do: ["fetch pages"], else: []),
        Enum.map(held[:other] || [], &"use #{&1}"),
        phrase(held[:mcp], fn
          [one] -> "use the MCP tool #{one}"
          many -> "use the MCP tools #{words(many)}"
        end),
        phrase(held[:write], &"write #{words(&1)}"),
        phrase(held[:edit], &"edit #{words(&1)}"),
        phrase(held[:shell], &"run #{words(programs(&1))} in the shell")
      ])

    warning =
      if held[:shell], do: " A program it may run can do anything that program can.", else: ""

    "Without asking, a run may #{words(does)}.#{warning}"
  end

  @tools %{"mcp" => :mcp, "write_file" => :write, "edit_file" => :edit, "shell" => :shell}

  defp kind_of("publish_artifact"), do: :publish
  defp kind_of("web_fetch"), do: :fetch

  defp kind_of(rule) do
    with [tool, rest] <- String.split(rule, "(", parts: 2),
         true <- String.ends_with?(rest, ")") do
      Map.get(@tools, tool, :other)
    else
      _ -> :other
    end
  end

  defp argument(rule) do
    case {kind_of(rule), String.split(rule, "(", parts: 2)} do
      {kind, [_tool, rest]} when kind != :other -> String.slice(rest, 0..-2//1)
      _ -> rule
    end
  end

  defp programs(programs),
    do: programs |> Enum.map(&String.replace(&1, ["\"", "'"], "")) |> Enum.uniq()

  defp phrase(nil, _say), do: []
  defp phrase(items, say), do: [say.(items)]

  defp words([one]), do: one
  defp words([first, second]), do: "#{first} and #{second}"

  defp words(items) do
    {rest, [last]} = Enum.split(items, -1)
    "#{Enum.join(rest, ", ")}, and #{last}"
  end

  defp left_out(n) when is_integer(n) and n > 0 do
    steps = if n == 1, do: "step is", else: "steps are"
    "#{n} earlier #{steps} not in the prompt; add what a run needs."
  end

  defp left_out(_none), do: nil

  defp runs(draft) do
    budget = get_in(draft, ["terms", "budget_micros"])

    cost =
      if is_integer(budget),
        do: ", up to #{"$" <> :erlang.float_to_binary(budget / 1_000_000, decimals: 2)} a run",
        else: ""

    title = get_in(draft, ["artifact", "title"])

    "Runs as you, on #{draft["profile"] || "this session's profile"}#{cost}; each run is a new version of #{quoted(title)}."
  end

  defp by(%{"by_name" => name}) when is_binary(name) and name != "", do: "#{name} "
  defp by(_data), do: "The owner "

  defp quoted(nil), do: "the report"
  defp quoted(title), do: "\"#{title}\""
end
