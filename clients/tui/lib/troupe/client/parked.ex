defmodule Troupe.Client.Parked do
  @moduledoc """
  A pod session parked because its pod would not run it as its agent (`failed_reason:
  "agent_not_here"`): its profile stopped offering the agent it ran as, so the plane made it
  read-only rather than fail every wake. Its owner moves it to an agent the profile offers
  now (`session.agent.set`); it is asleep again then, and `/agent` wakes it as that agent.

  The sentences `/agent` and HQ say it in, the same the desktop app says in its banner and
  its buttons. A session row says whether it is parked; the plane's refusals say who may move
  it and which agents there are to move it to.
  """

  @reason "agent_not_here"

  @typedoc "The agent that is gone (`nil` where the row does not say), its profile and team."
  @type t :: %{agent: String.t() | nil, profile: String.t() | nil, team: String.t() | nil}

  @doc "Whether a plane's session row, or a listing's, is one parked for its agent."
  @spec parked?(map()) :: boolean()
  def parked?(%{"state" => "read_only", "failed_reason" => @reason}), do: true
  def parked?(%{state: :read_only, failed_reason: @reason}), do: true
  def parked?(_row), do: false

  @doc "The session a plane's row describes, if it is parked for its agent."
  @spec of(map()) :: {:ok, t()} | :not_parked
  def of(%{} = row) do
    if parked?(row),
      do: {:ok, %{agent: row["agent"], profile: row["profile"], team: row["team"]}},
      else: :not_parked
  end

  @doc "What HQ's row says before the title of a session parked for its agent."
  @spec tag() :: String.t()
  def tag, do: "parked: its agent is gone"

  @doc "The line `/agent` alone says: which agent is gone and the ones to move it to."
  @spec listing(t(), [String.t()]) :: String.t()
  def listing(parked, []) do
    "its agent #{gone(parked)} is no longer offered, and #{profile(parked)} offers none to " <>
      "move it to"
  end

  def listing(parked, agents) do
    "its agent #{gone(parked)} is no longer offered; move it to: " <>
      Enum.join(agents, ", ")
  end

  @doc "What a move says once it is done, as the session wakes."
  @spec moved(String.t()) :: String.t()
  def moved(agent), do: "moved to #{agent}; waking"

  @doc "What a move says when the plane has it asleep but there is no place to wake it in yet."
  @spec moved_waiting(String.t(), String.t()) :: String.t()
  def moved_waiting(agent, waiting), do: "moved to #{agent}; #{waiting}"

  @doc "What `/agent` says of a session that is not parked for its agent."
  @spec not_parked() :: String.t()
  def not_parked do
    "this session is not parked for its agent, so there is nothing to move: /agent moves a " <>
      "read-only session whose agent its profile no longer offers"
  end

  @doc "What `/agent` says of a session on this computer, which is never parked so."
  @spec local() :: String.t()
  def local do
    "this session runs on this computer, where no session is parked for its agent: /agent " <>
      "moves one on the platform"
  end

  @doc "What the plane's refusal of a move says: its own words where it gave some."
  @spec refusal(map()) :: String.t()
  def refusal(%{message: "forbidden", data: %{"required_role" => "owner"}}), do: not_owner()
  def refusal(%{message: "forbidden", data: %{"reason" => said}}) when is_binary(said), do: said
  def refusal(%{message: "forbidden"}), do: not_owner()
  def refusal(%{data: %{"reason" => said}}) when is_binary(said), do: said
  def refusal(%{code: -32_601}), do: "this plane does not move a session to another agent yet"
  def refusal(%{message: said}) when is_binary(said), do: said
  def refusal(other), do: inspect(other)

  defp not_owner, do: "only the session's owner can move it to another agent"

  defp gone(%{agent: agent}) when is_binary(agent), do: agent
  defp gone(_parked), do: "(not named)"

  defp profile(%{profile: profile}) when is_binary(profile), do: profile
  defp profile(_parked), do: "its profile"
end
