defmodule Troupe.Plane.Notifications.App do
  @moduledoc """
  The built-in channel instance `app`: a client the person has open, told over their watch
  (`Troupe.Plane.Remote.Watch`, `GET /v1/relay/watch`).

  Each open watch joins a process group named by its person, on every replica
  (`watching/1`); a delivery is handed to each watch in the group, and **delivered once
  one of them acknowledges it**: the watch answers as it takes the frame for its socket,
  before it writes it. The acknowledgement is the watch process's and not the client's:
  the watch protocol has no answer from a client to a notification, and a frame a live
  socket takes is written to it at once, so the one gap is a client that went away between
  the two, which closes its socket. No watch in the group, or none answering within
  `:notification_ack_ms` (five seconds), is a retry: a person who opens a client during the
  backoff is told then, and one who does not is recorded as not told, `undelivered`.

  A run's ending goes out as the `trigger.run_ended` it always was (Decision 1140's frame,
  unchanged); a session's `waiting`, `turn_ended` or `loop_stopped` as
  `notifications.event`, the fixed payload.
  """

  @behaviour Troupe.Plane.Notifications.Channel

  @scope __MODULE__
  @ack_ms 5_000

  @doc "The process group scope, started by the plane's application on every replica."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg), do: %{id: __MODULE__, start: {:pg, :start_link, [@scope]}}

  @doc "Put the calling watch in its person's group, until it exits."
  @spec watching(String.t()) :: :ok
  def watching(subject), do: :pg.join(@scope, {:watch, subject}, self())

  @impl true
  def reaches?(_subject), do: true

  @impl true
  def deliver(subject, _instance, event) do
    case watches(subject) do
      [] ->
        {:error, {:retry, "no app of theirs was open"}}

      pids ->
        ref = make_ref()
        Enum.each(pids, &send(&1, {:notification_event, event, {self(), ref}}))

        receive do
          {:notification_told, ^ref} -> :ok
        after
          Application.get_env(:troupe_plane, :notification_ack_ms, @ack_ms) ->
            {:error, {:retry, "no open app took it"}}
        end
    end
  end

  @doc """
  What a watch does with a delivery handed to it: acknowledge it to the sender, and the
  frame to write. Called by `Troupe.Plane.Remote.Watch`.
  """
  @spec take(map(), {pid(), reference()}) :: {String.t(), map()}
  def take(event, {from, ref}) do
    send(from, {:notification_told, ref})

    case event do
      %{"run" => ended} when is_map(ended) -> {"trigger.run_ended", ended}
      event -> {"notifications.event", event}
    end
  end

  defp watches(subject), do: :pg.get_members(@scope, {:watch, subject})
end
