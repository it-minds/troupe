defmodule Troupe.Plane.Sessions.AgentMove do
  @moduledoc """
  A session moved to another agent its profile offers (#1267): the way back for one parked
  because its pod would not run it as its agent (`failed_reason: "agent_not_here"`), and the
  way an administrator carries a profile's sessions across an agent's rename.

  **What it may move to.** An agent the profile offers now, under the session's team's
  grant: `profiles.list`'s `agents`, the channel's current version with the profile's rule
  and the grant applied. A session pinned to another version is owed a raise to the current
  one with the move, by whoever moved it, so its next start runs on the version that offers
  the agent; its pin moves when a pod starts it there, as any raise's does.

  **What a move does.** A parked session is `dormant` again, its `failed_reason` gone, and
  the next open wakes it as the new agent. One asleep or waiting for a place keeps its state
  and is started as the new agent next. One running is not touched: its tree runs as it was
  started until it sleeps. Each moved session is one audit row, `session.agent.set`, with
  who, from, to, how (`owner`, `admin` or `bulk`) and the version a raise was owed to.

  A spawned or forked session is a row of its own, parked and moved on its own. A subagent
  inside a tree is never a row: the pod drops one its profile does not offer.
  """

  alias Troupe.Plane.{Audit, Bundles, Fleet, Identity, ProfileView, Sessions}
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Protocol.{Error, Words}

  @parked "agent_not_here"

  @doc "Whether a session is parked because its pod would not run it as its agent."
  @spec parked?(Session.t()) :: boolean()
  def parked?(%Session{state: "read_only", failed_reason: @parked}), do: true
  def parked?(%Session{}), do: false

  @doc """
  The agents a session may run as on its profile now, under its team's grant. A session
  whose team is gone or may no longer use the profile has none to move to, and is refused
  `forbidden` saying so.
  """
  @spec offered(Session.t()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def offered(%Session{} = session) do
    with {:ok, team} <- granted(session) do
      entitlements = Identity.entitlements_for(team, session.profile)
      %{agents: agents} = ProfileView.offering(session.profile, entitlements)
      {:ok, agents}
    end
  end

  @doc """
  Move one parked session to `agent`, as `actor` (a subject), `via` `owner` or `admin`.
  Refused `conflict` for a session not parked for its agent, and `invalid_params` with
  `field: "agent"` and the `agents` there are for one the profile does not offer.
  """
  @spec move(Session.t(), term(), String.t(), String.t()) :: {:ok, Session.t()} | {:error, Error.t()}
  def move(%Session{} = session, agent, actor, via) do
    with :ok <- must_be_parked(session),
         {:ok, name} <- agent_name(agent),
         {:ok, agents} <- offered(session),
         :ok <- one_of(session, name, agents) do
      case Sessions.unpark_as(session.id, name) do
        {:ok, moved} -> {:ok, moved(moved, session.agent, actor, via)}
        {:error, :not_parked} -> must_be_parked(Sessions.get(session.id) || session)
      end
    end
  end

  @doc """
  Move every session on `profile` recorded as running as `from` to `to`, as `actor`, among
  the teams an administrator sees (`:all` for every one). `to` must be an agent the profile
  offers, its rule applied. Each session is moved as one is, its own team's grant checked;
  one running is left and counted, and one its team may not run `to` is named with why.
  """
  @spec move_all(String.t(), term(), term(), String.t(), :all | [Ecto.UUID.t()]) ::
          {:ok, map()} | {:error, Error.t()}
  def move_all(profile, from, to, actor, teams) do
    with {:ok, from} <- agent_name(from, "from"),
         {:ok, to} <- agent_name(to, "to"),
         :ok <- not_same(from, to),
         :ok <- profile_offers(profile, to) do
      results =
        for session <- Sessions.naming_agent(profile, from, teams),
            do: {session, move_one(session, from, to, actor)}

      {:ok,
       %{
         profile: profile,
         from: from,
         to: to,
         moved: Enum.count(results, fn {_s, result} -> result == :moved end),
         running: Enum.count(results, fn {_s, result} -> result == :running end),
         refused:
           for {session, {:refused, %Error{data: data}}} <- results do
             %{session_id: session.id, reason: data[:reason] || data["reason"]}
           end
       }}
    end
  end

  # A parked one is moved as one is; one asleep or waiting has its row renamed; one running
  # is left, since its tree runs as it was started.
  defp move_one(%Session{state: "active"}, _from, _to, _actor), do: :running

  defp move_one(%Session{state: "read_only"} = session, _from, to, actor) do
    case move(session, to, actor, "bulk") do
      {:ok, _moved} -> :moved
      {:error, error} -> {:refused, error}
    end
  end

  defp move_one(%Session{} = session, from, to, actor) do
    with {:ok, agents} <- offered(session),
         :ok <- one_of(session, to, agents) do
      case Sessions.rename_agent(session.id, from, to) do
        {:ok, renamed} ->
          moved(renamed, from, actor, "bulk")
          :moved

        {:error, :moved} ->
          :running
      end
    else
      {:error, error} -> {:refused, error}
    end
  end

  # The raise owed and the audit row, then the row as it is now.
  defp moved(session, from, actor, via) do
    raised_to = owe_raise(session, actor)

    {:ok, _audit} =
      Audit.record(actor, "session.agent.set", session.id, %{
        "profile" => session.profile,
        "from" => from,
        "to" => session.agent,
        "via" => via,
        "raised_to" => raised_to
      })

    Sessions.get(session.id)
  end

  # The version that offers the agent is the channel's current one; a session pinned to
  # another is owed the raise there, as its owner asking for one would owe it.
  defp owe_raise(session, actor) do
    with %{config_bundle_channel: channel} <- Fleet.get_profile(session.profile),
         %{version: version} = current <- Bundles.current(channel),
         true <- session.bundle_version != version or (session.bundle_channel || channel) != current.channel,
         {:ok, _owed} <- Sessions.owe_raise(session.id, version, actor) do
      version
    else
      _not_owed -> nil
    end
  end

  defp must_be_parked(%Session{} = session) do
    if parked?(session) do
      :ok
    else
      {:error,
       Error.new(:conflict, %{
         reason: "this session is not parked for its agent, so there is nothing to move it from",
         state: session.state,
         failed_reason: session.failed_reason
       })}
    end
  end

  defp granted(%Session{team_id: team_id, profile: profile} = session) do
    team = team_id && Identity.fetch_team(team_id)

    if team && Identity.granted?(team, profile) do
      {:ok, team}
    else
      {:error,
       Error.new(:forbidden, %{
         reason: "this session's team may no longer use #{profile}, so it runs as no agent there",
         session_id: session.id
       })}
    end
  end

  defp one_of(session, name, agents) do
    if name in agents do
      :ok
    else
      {:error,
       Error.new(:invalid_params, %{
         field: "agent",
         agent: name,
         agents: agents,
         reason: not_offered(name, session.profile, agents)
       })}
    end
  end

  defp profile_offers(profile, name) do
    case Fleet.get_profile(profile) do
      nil ->
        {:error, Error.new(:not_found, %{kind: "profile", name: profile})}

      _row ->
        %{agents: agents} = ProfileView.offering(profile, [])

        if name in agents,
          do: :ok,
          else:
            {:error,
             Error.new(:invalid_params, %{field: "to", agent: name, agents: agents, reason: not_offered(name, profile, agents)})}
    end
  end

  @doc "The sentence a refused move says: the agent, the profile and what it offers instead."
  @spec not_offered(String.t(), String.t(), [String.t()]) :: String.t()
  def not_offered(name, profile, []), do: "#{profile} offers no agent a session can run as, so not #{name}"

  def not_offered(name, profile, agents),
    do: "#{profile} does not offer #{name}; it offers #{Words.and_list(agents)}"

  defp not_same(same, same),
    do: {:error, Error.new(:invalid_params, %{field: "to", reason: "from and to are the same agent, #{same}"})}

  defp not_same(_from, _to), do: :ok

  defp agent_name(name, field \\ "agent")
  defp agent_name(name, _field) when is_binary(name) and name != "", do: {:ok, name}

  defp agent_name(_other, field),
    do: {:error, Error.new(:invalid_params, %{field: field, reason: "#{field} is an agent's name"})}
end
