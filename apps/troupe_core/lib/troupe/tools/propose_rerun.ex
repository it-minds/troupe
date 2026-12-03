defmodule Troupe.Tools.ProposeRerun do
  @moduledoc """
  The person's request to put a report on a schedule, raised by the agent (#1355): the same
  `proposal_made` the harness's rule writes at a rest (`Troupe.Session.Proposals`), with the
  same draft (the instruction, the sources read, the publish line, the terms) and the same
  check by the plane. The card is the person's to answer; the agent schedules nothing.

  Only where a proposal can be made: a session a person started, on a host that installed
  where proposals are checked (`Troupe.Proposals`), which a pod does and a person's machine
  does not. A trigger's run and a session another agent started do not have it. It is not
  held to the rule's once per artifact, since the person asked; it is refused in a turn no
  words of theirs began, and where nothing could be turned on (the plane's triggers kept in
  a repository, a profile that would stop a run, the team's switch, the limit), its answer
  says why in the plane's words and no card is made.
  """

  @behaviour Troupe.Tool

  alias Troupe.Session.{Log, Proposals}
  alias Troupe.Tool

  @impl Troupe.Tool
  def name, do: "propose_rerun"

  @impl Troupe.Tool
  def description do
    """
    Put a rerun of a report this session published to the person as a card they answer: a trigger that makes it again on a schedule and publishes the result as its next version. Call it only when the person asked in this turn for the report to be rerun or scheduled; never offer one on your own. You schedule nothing: the person turns it on, edits it or declines it on the card.

    `artifact`: the id of an artifact this session published (the `id` publish_artifact answered). `schedule`: the person's words (every day, every weekday, every Monday, every week, every month) or five-field cron in UTC. `instruction`: optional, what each run is asked to do, where the person said something other than what made the report.

    When nothing can be proposed, the answer says why: tell the person that, in its words.
    """
    |> String.trim()
  end

  @impl Troupe.Tool
  def schema do
    %{
      "type" => "object",
      "properties" => %{
        "artifact" => %{
          "type" => "string",
          "description" => "The id of an artifact this session published."
        },
        "schedule" => %{
          "type" => "string",
          "description" =>
            "When it reruns: every day, every weekday, every Monday (or another day), every week, every month, or five-field cron in UTC."
        },
        "instruction" => %{
          "type" => "string",
          "description" =>
            "Optional: what each run is asked to do; left out, what the person said when the report was made."
        }
      },
      "required" => ["artifact", "schedule"]
    }
  end

  # The card is the person's question; the call asks nothing of its own.
  @impl Troupe.Tool
  def default_permission, do: :auto

  @impl Troupe.Tool
  def available?(nil), do: false

  def available?(session_id),
    do: Troupe.Proposals.proposes?() and started_by_a_person?(session_id)

  # Read off the session's `session_created`, among its first events and never changed: an
  # `origin` that is not a person's is a trigger's run or another agent's session, which
  # already recurs.
  defp started_by_a_person?(session_id) do
    case Enum.find(Log.replay_between(session_id, 0, 8), &(&1.type == "session_created")) do
      %{data: data} ->
        case data["origin"] do
          nil -> true
          %{"kind" => "user"} -> true
          _other -> false
        end

      _none ->
        false
    end
  catch
    :exit, _gone -> false
  end

  @impl Troupe.Tool
  def run(args, ctx) do
    with {:ok, artifact} <- Tool.fetch_string(args, "artifact"),
         {:ok, schedule} <- Tool.fetch_string(args, "schedule") do
      instruction = if is_binary(args["instruction"]), do: args["instruction"]

      case Proposals.request(ctx.session_id, artifact, schedule, instruction) do
        {:ok, data} ->
          {:ok,
           "Proposed: a card in the session asks whether to #{lower(data["title"])} " <>
             "(#{get_in(data, ["draft", "source", "cron"])} UTC). Nothing is scheduled until the person turns it on there; " <>
             "they can edit the schedule, the prompt and the budget first, or decline it."}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp lower("Rerun" <> rest), do: "rerun" <> String.trim_trailing(rest, "?")
  defp lower(title), do: title
end
