defmodule Troupe.Plane.Notifications.Events do
  @moduledoc """
  The plane's notification events, in the one shape every channel is handed (#1345).

  ## The payload

      %{
        "id" => "<session id>:<the occurrence>" | "run:<run id>:<ended at>",
        "event" => "waiting" | "turn_ended" | "loop_stopped" | "run_ended" | "run_failed",
        "session_id" => "...",
        "team" => "engineering" | nil,
        "trigger" => "triage" | nil,
        "state" => "waiting" | "idle" | "done" | "failed" | ...,
        "reason" => "approval" | "question" | "goal_complete" | "agent_failed" | ... | nil,
        "link" => "https://plane.example/app#/session/<id>" | nil,
        "at" => "2026-12-03T10:00:00Z"
      }

  `id` names the occurrence and is the delivery's idempotency key: the same across retries
  and across a pod saying the same thing twice. `reason` is a word the harness or the run
  gave, cut at 200 bytes, never what the session said. `link` opens the session in the web
  app, and is `nil` on a plane that ships without one. A run's ending carries `run` beside
  these, the `trigger.run_ended` fields its two older frames are made of (the watch's and
  Web Push's), which stay as they were.

  ## Where they come from

  A run's ending from `Troupe.Plane.Triggers.Notify.tell/3`, as before. A pod session's
  `waiting`, `turn_ended` and `loop_stopped` from the pod's `session.lifecycle` report
  (`session/2`): the pod sees each event as its session logs it, where the plane's own
  record of a session, the `session.status` report, is sent at most twice a second and can
  fold a turn that ended and began again inside one report into none.
  """

  alias Troupe.Plane.Identity.Team
  alias Troupe.Plane.Notifications
  alias Troupe.Plane.Notifications.Deliveries
  alias Troupe.Plane.{Repo, Sessions}
  alias Troupe.Plane.Sessions.Session

  @session_events ~w(waiting turn_ended loop_stopped)
  @reason_bytes 200

  @doc "The events a pod reports of a session; the other two are a trigger run's."
  @spec session_events() :: [String.t()]
  def session_events, do: @session_events

  @doc """
  A pod's `session.lifecycle` report: `{session_id, epoch, event, key, state, reason}`.
  Told to everybody who may read the session (`Troupe.Plane.Sessions.readers/1`: its owner,
  those on its ACL, and its team's members where it is given to the team), each under their
  own choices, one delivery to each on each instance; a report from a pod on an older epoch
  than the session's, about a session the plane does not have, or of an event that is not
  one of the three, is dropped.
  """
  @spec session(map()) :: :ok | {:error, :stale_epoch | :not_found | :invalid}
  def session(%{"session_id" => id, "event" => event, "key" => key} = report)
      when is_binary(id) and event in @session_events and is_binary(key) and key != "" do
    with %Session{} = session <- Repo.get(Session, id) || {:error, :not_found},
         :ok <- fresh(session, report["epoch"]) do
      payload = %{
        "id" => "#{session.id}:#{key}",
        "event" => event,
        "session_id" => session.id,
        "team" => team_name(session.team_id),
        "trigger" => nil,
        "state" => word(report["state"]) || session.status,
        "reason" => word(report["reason"]),
        "link" => link(session.id),
        "at" => DateTime.to_iso8601(DateTime.utc_now())
      }

      Deliveries.tell(payload, Sessions.readers(session))
    end
  end

  def session(_report), do: {:error, :invalid}

  @doc """
  A trigger run's ending, `outcome` as `trigger.run_ended` carries it, told to `subjects`.
  """
  @spec run(map(), [String.t()]) :: :ok
  def run(outcome, subjects) do
    at = outcome["ended_at"] || DateTime.to_iso8601(DateTime.utc_now())

    payload = %{
      "id" => "run:#{outcome["run_id"]}:#{at}",
      "event" => Notifications.run_event(outcome),
      "session_id" => outcome["session_id"],
      "team" => outcome["team"],
      "trigger" => outcome["trigger"],
      "state" => outcome["state"],
      "reason" => word(outcome["failed_reason"] || outcome["done_reason"]),
      "link" => outcome["session_id"] && link(outcome["session_id"]),
      "at" => at,
      "run" => outcome
    }

    Deliveries.tell(payload, subjects)
  end

  @doc """
  Where a session opens in the web app: the plane's own address and the app's mount, then
  `#/session/<id>`, the link a pushed notification opens. Relative where the plane names no
  address of its own; `nil` where it ships without the app.
  """
  @spec link(String.t()) :: String.t() | nil
  def link(session_id) do
    case Application.get_env(:troupe_plane, :app_url, "/app") do
      "" ->
        nil

      app ->
        base = Application.get_env(:troupe_plane, :base_url)

        mount =
          if is_binary(base) and base != "",
            do: URI.to_string(URI.merge(String.trim_trailing(base, "/") <> "/", app)),
            else: app

        String.trim_trailing(mount, "/") <> "#/session/" <> URI.encode_www_form(session_id)
    end
  end

  # A report from a pod on an older epoch than the session's is from one that was fenced.
  defp fresh(%Session{epoch: epoch}, reported) when is_integer(reported) and reported < epoch,
    do: {:error, :stale_epoch}

  defp fresh(_session, _reported), do: :ok

  defp team_name(nil), do: nil

  defp team_name(team_id) do
    case Repo.get(Team, team_id) do
      %Team{name: name} -> name
      nil -> nil
    end
  end

  defp word(text) when is_binary(text) and text != "" do
    if byte_size(text) <= @reason_bytes,
      do: text,
      else: String.slice(text, 0, @reason_bytes - 3) <> "..."
  end

  defp word(_none), do: nil
end
