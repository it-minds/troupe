defmodule Troupe.Plane.Sessions.Toolkit do
  @moduledoc """
  The configuration bundle a session's last turn ran with (#1562), which the console calls
  the session's toolkit: the version and hash the pod said as the turn began, and when. One
  record per session, on its row, moved on by its next turn and gone with the row; never a
  history, since what is asked is what the session had at its last turn and whether that is
  the channel's current bundle now.

  **A turn says so.** The pod's `session.memory.read`, asked as each turn of a pod session
  begins, carries `bundle: {version, hash}`, the pin the session's tree runs on; `turn/2`
  keeps it. A session on a channel with nothing published runs on no bundle and names none,
  so its row keeps nothing. The row's `bundle_version` is the pin the plane resolved at the
  session's activation; this is what a turn ran with, which a raise applied at the root's
  rest moves between activations.

  **Current or behind.** `standing/1` compares each record's hash with the current bundle of
  the channel the session's pin names (its row's `bundle_channel`, else its profile's
  channel) at the time of asking: equal is `"current"`; anything else, a channel with nothing
  current among it, is `"behind"`. A version pinned on purpose that its channel has moved
  past is behind too: the word says whether the channel moved on, not whether the session
  may move.
  """

  import Ecto.Query

  alias Troupe.Plane.{Bundles, Fleet, Repo}
  alias Troupe.Plane.Sessions.Session

  @typedoc "What a session's last turn ran with: the bundle's version and hash, and when the turn began."
  @type turn :: %{version: pos_integer(), hash: String.t(), at: DateTime.t()}

  @doc """
  A pod's session's turn is beginning on `reported`, `{version, hash}` as the pod names its
  pin: kept as what the turn ran with, over what the turn before it said. Anything else
  (a pin to nothing, a report with no hash) keeps the row as it is.
  """
  @spec turn(Session.t(), term()) :: :ok
  def turn(%Session{id: id}, %{"version" => version, "hash" => hash})
      when is_integer(version) and version > 0 and is_binary(hash) and hash != "" do
    {_count, _rows} =
      Repo.update_all(from(s in Session, where: s.id == ^id),
        set: [turn_bundle_version: version, turn_bundle_hash: hash, turn_bundle_at: DateTime.utc_now()]
      )

    :ok
  end

  def turn(%Session{}, _nothing_reported), do: :ok

  @doc "What the session's last turn ran with, or `nil` for a session that has had no turn on a pod."
  @spec last_turn(Session.t()) :: turn() | nil
  def last_turn(%Session{turn_bundle_version: version, turn_bundle_hash: hash, turn_bundle_at: %DateTime{} = at})
      when is_integer(version) and is_binary(hash),
      do: %{version: version, hash: hash, at: at}

  def last_turn(_session), do: nil

  @doc """
  For each of these sessions that has had a turn on a pod, what that turn ran with and
  whether it is the channel's current bundle now: `%{version, hash, at, standing}` by id,
  `standing` `"current"` or `"behind"`. Absent for one with no record. What the session
  listing carries beside `memory`; the channel's current bundle is read once per channel.
  """
  @spec standing([Session.t()]) :: %{String.t() => map()}
  def standing(sessions) when is_list(sessions) do
    {standings, _cache} =
      Enum.reduce(sessions, {%{}, %{profiles: %{}, channels: %{}}}, fn session, {acc, cache} ->
        case last_turn(session) do
          nil ->
            {acc, cache}

          record ->
            {channel, cache} = channel_of(session, cache)
            {current, cache} = current_of(channel, cache)
            word = if current && current.hash == record.hash, do: "current", else: "behind"
            {Map.put(acc, session.id, Map.put(record, :standing, word)), cache}
        end
      end)

    standings
  end

  # The channel the session's pin names: its row's, else its profile's.
  defp channel_of(%Session{bundle_channel: channel}, cache) when is_binary(channel), do: {channel, cache}

  defp channel_of(%Session{profile: profile}, %{profiles: profiles} = cache) do
    case Map.fetch(profiles, profile) do
      {:ok, channel} ->
        {channel, cache}

      :error ->
        channel =
          case Fleet.get_profile(profile) do
            %{config_bundle_channel: channel} -> channel
            nil -> nil
          end

        {channel, %{cache | profiles: Map.put(profiles, profile, channel)}}
    end
  end

  defp current_of(nil, cache), do: {nil, cache}

  defp current_of(channel, %{channels: channels} = cache) do
    case Map.fetch(channels, channel) do
      {:ok, current} -> {current, cache}
      :error -> with_current(channel, Bundles.current(channel), cache)
    end
  end

  defp with_current(channel, current, %{channels: channels} = cache),
    do: {current, %{cache | channels: Map.put(channels, channel, current)}}
end
