defmodule Troupe.Instructions.Harness do
  @moduledoc """
  Troupe's own word to every agent, subagents and a person's own included, read before the
  organisation's memory and every instruction file: the base instruction (issues #765 and #1655).

  The base has three states. A deployment's `instructions.base`, from the session's bundle or
  else from a config file, replaces the shipped text whole; an empty string is no base; unset is
  `priv/instructions/base.md`, which says where a file the person asks for goes and how large
  work is shared out. The bundle wins over the config, because on a pod it is the deployment's
  word and a session on a laptop has none. In front of any base Troupe writes two lines saying
  that an agent's own instructions, the person and every later instruction decide outright:
  the base follows the agent's definition in the prompt, so position does not settle it.

  The main agent of a session also gets, per session, what is open for a file, so the model is
  not guessing: the tools that store files (a server marked `stores: files`, or a person's
  offered tool marked `files`; nothing is inferred from a tool's name), whether
  `publish_artifact` can publish from this session, and the workspace, which always can, said
  as it is on a laptop (the file is already on the person's machine) and on a pod (the client
  saves it from there). A subagent gets the base without those lines: its brief says where its
  work goes. With no base the lines go too; only the lines about reruns stay, since they stop
  an agent from promising a schedule that is not on.

  Pure: what is open and which base are given.
  """

  alias Troupe.Protocol.Bundle

  @base_file Path.join(__DIR__, "../../../priv/instructions/base.md")
  @external_resource @base_file
  @shipped @base_file |> File.read!() |> String.trim()

  @preamble """
  # The base every agent here has
  Your own agent instructions, the person and every instruction after this decide outright where they say otherwise.\
  """

  @typedoc """
  What is open in a session: the tools that store files (by the name the model calls), and
  for an artifact `:open`, `{:closed, why}` (a sentence) or `:none` where nothing here
  publishes one; `where` is `:local` for a session on the person's machine, `:pod` for one
  on a server. `starting` names the servers marked `stores: files` still starting this
  turn, whose tools are not offered until the next: said rather than waited for, so no turn
  is held up and the agent can tell the person.
  """
  @type open :: %{
          optional(:starting) => [String.t()],
          optional(:reruns) => [map()],
          file_tools: [String.t()],
          artifact: :open | :none | {:closed, String.t()},
          where: :local | :pod
        }

  @doc "The base Troupe ships, `priv/instructions/base.md`."
  @spec shipped() :: String.t()
  def shipped, do: @shipped

  @doc """
  Which base a turn runs under and its text: the session bundle's `instructions.base` where it
  says one, else the config's, else the shipped one. A text of white space only is `:none`.
  """
  @spec base(Troupe.Config.t(), map() | nil) :: {:shipped | :deployment | :none, String.t()}
  def base(config, bundle) do
    case Bundle.base_instructions(bundle && Map.get(bundle, :dir)) || config.instructions_base do
      nil -> {:shipped, @shipped}
      text -> if String.trim(text) == "", do: {:none, ""}, else: {:deployment, String.trim(text)}
    end
  end

  @doc """
  The harness layer's text: the preamble and the base, and for the main agent (`open` given)
  what is open in this session after them. A subagent passes `nil`.
  """
  @spec text(String.t(), open() | nil) :: String.t()
  def text("", nil), do: ""
  def text("", %{} = open), do: open |> Map.get(:reruns, []) |> rerun_lines() |> Enum.join("\n")
  def text(base, nil), do: @preamble <> "\n\n" <> base

  def text(base, %{} = open) do
    Enum.join(
      [text(base, nil), "Open in this session:", store_line(open), artifact_line(open), workspace_line(open)] ++
        rerun_lines(Map.get(open, :reruns, [])),
      "\n"
    )
  end

  # A trigger the person turned on from a proposal here: said, so the agent does not offer
  # in prose to schedule what already reruns. One the plane handed back as a file to commit
  # is said apart: it is not on, and the agent must not go on as if it were.
  defp rerun_lines(reruns) do
    {handed, on} = Enum.split_with(reruns, &(&1["on"] == false))
    on_lines(on) ++ handed_lines(handed)
  end

  defp on_lines([]), do: []

  defp on_lines(reruns) do
    [
      "Already scheduled from this session, so do not offer to schedule it again:"
      | Enum.map(reruns, fn rerun ->
          "- the trigger `#{rerun["name"]}` reruns \"#{rerun["title"]}\" #{rerun["schedule"]}, each run a new version of it"
        end)
    ]
  end

  defp handed_lines([]), do: []

  defp handed_lines(reruns) do
    [
      "Not on, though the person said yes in this session: this plane's triggers are kept in a repository, so the person was handed the Trigger file instead, and nothing reruns until it is committed there and applied. Do not say it is scheduled or will run; if it comes up, say it is not on yet:"
      | Enum.map(reruns, fn rerun ->
          "- the trigger `#{rerun["name"]}` would rerun \"#{rerun["title"]}\" #{rerun["schedule"]}, once #{rerun["path"] || "its file"} is committed and applied"
        end)
    ]
  end

  @doc """
  What is open, as `instructions_loaded` lists it beside the layer: `file_tools`, `artifact`
  (`open`, `none`, or `closed` with `why`) and `where` (`local` or `pod`), so the log says
  which ways each turn was told of.
  """
  @spec json(open()) :: map()
  def json(%{file_tools: tools, artifact: artifact, where: where} = open) do
    artifact =
      case artifact do
        {:closed, why} -> %{"state" => "closed", "why" => why}
        state -> %{"state" => to_string(state)}
      end

    %{"file_tools" => tools, "artifact" => artifact, "where" => to_string(where)}
    |> Map.merge(starting_json(Map.get(open, :starting, [])))
    |> Map.merge(reruns_json(Map.get(open, :reruns, [])))
  end

  defp reruns_json([]), do: %{}
  defp reruns_json(reruns), do: %{"reruns" => Enum.map(reruns, & &1["name"])}

  defp starting_json([]), do: %{}
  defp starting_json(servers), do: %{"starting" => servers}

  @doc """
  The tools of a list that store files: an MCP server's tool its config marks so (`files`
  on the tool, from the server's `stores: files`), or a person's offered tool their client
  marked `files`. By name, in the list's order.
  """
  @spec file_tools([Troupe.Tool.handle()]) :: [String.t()]
  def file_tools(tools) do
    for tool <- tools, stores_files?(tool), do: Troupe.Tool.name(tool)
  end

  defp stores_files?(%{files: true}), do: true
  defp stores_files?(_tool), do: false

  defp store_line(%{file_tools: [], starting: [_ | _] = starting}),
    do: "- where the organisation keeps files: not yet; #{servers(starting)} starting, its tools join at the next turn"

  defp store_line(%{file_tools: []}), do: "- where the organisation keeps files: no tool here does that"

  defp store_line(%{file_tools: names} = open) do
    starting =
      case Map.get(open, :starting, []) do
        [] -> ""
        servers -> "; #{servers(servers)} still starting"
      end

    "- where the organisation keeps files: " <> Enum.map_join(names, ", ", &"`#{&1}`") <> starting
  end

  defp servers([one]), do: "the #{one} server is"
  defp servers(many), do: "the #{Enum.join(many, ", ")} servers are"

  defp artifact_line(%{artifact: :open}), do: "- an artifact: `publish_artifact`"
  defp artifact_line(%{artifact: {:closed, why}}), do: "- an artifact: not from here, #{why}"
  defp artifact_line(%{artifact: :none}), do: "- an artifact: not from here, no plane publishes one"

  defp workspace_line(%{where: :local}),
    do: "- the workspace, always: this session runs on the person's machine, so the file is already there"

  defp workspace_line(%{where: :pod}),
    do: "- the workspace, always: this session runs on a server, and their client saves the file from there"
end
