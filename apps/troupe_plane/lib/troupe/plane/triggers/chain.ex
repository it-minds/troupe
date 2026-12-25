defmodule Troupe.Plane.Triggers.Chain do
  @moduledoc """
  Where a rerun's next run starts from, and the one place that reads and moves it.

  A run starts on a copy of the files the last run that published left when it went to
  sleep, and the first on the files of the session the yes was said in. The head is a session
  id and an archive seq on the plane's row of the yes (`Troupe.Plane.Proposals.Made`), which
  goes when the trigger goes. It is run state: in no revision, no `Trigger` resource and no
  repository. On a plane whose repository holds the triggers the row waits under the team and
  the trigger's name, and counts for nothing until a commit makes the trigger.
  """

  import Ecto.Query

  alias Troupe.Plane.Proposals.Made
  alias Troupe.Plane.{Repo, Sessions}
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Triggers.{Run, Trigger}
  alias Troupe.Protocol.Error

  @gone "the session its files come from was erased; remove this rerun and turn it on again " <>
          "from a session that has them"

  @doc "Whether a yes made the trigger: a rerun of a session, not a prompt."
  @spec made?(Trigger.t()) :: boolean()
  def made?(%Trigger{id: id}), do: Repo.exists?(from(m in Made, where: m.trigger_id == ^id))

  @doc "The session and archive the next run starts from, or nil: a prompt, or a rerun from before there was one."
  @spec head(Trigger.t()) :: {String.t(), non_neg_integer()} | nil
  def head(%Trigger{id: id}) do
    case Repo.get_by(Made, trigger_id: id) do
      %Made{head_session_id: session, head_seq: seq} when is_binary(session) -> {session, seq}
      _ -> nil
    end
  end

  @doc "The head as a run's create takes it, or why it cannot be used."
  @spec source(Trigger.t()) ::
          {:ok, nil | %{session: Session.t(), seq: non_neg_integer()}} | {:error, Error.t()}
  def source(%Trigger{} = trigger) do
    case head(trigger) do
      nil ->
        {:ok, nil}

      {session_id, seq} ->
        case Sessions.get(session_id) do
          %Session{state: state} = session when state not in ["erased", "erasure_pending"] ->
            {:ok, %{session: session, seq: seq}}

          _gone ->
            {:error, Error.new(:conflict, %{reason: @gone})}
        end
    end
  end

  @doc "A run's session went to sleep: where the run published since the head did, the head is this session now."
  @spec asleep(String.t(), term(), term()) :: :ok
  def asleep(session_id, seq, epoch) when is_integer(seq) do
    with %Session{trigger_id: trigger_id, run_id: run_id} = session
         when is_binary(trigger_id) and is_binary(run_id) <- Sessions.get(session_id),
         true <- is_nil(epoch) or epoch == session.epoch,
         %Run{published_at: %DateTime{} = published} <- Repo.get(Run, run_id) do
      Repo.update_all(
        from(m in Made,
          where:
            m.trigger_id == ^trigger_id and not is_nil(m.head_session_id) and
              m.head_published_at < ^published
        ),
        set: [head_session_id: session_id, head_seq: seq, head_published_at: published]
      )
    end

    :ok
  end

  def asleep(_session_id, _seq, _epoch), do: :ok

  @doc "Give a trigger a commit made the head its name was kept under."
  @spec link(Trigger.t()) :: :ok
  def link(%Trigger{id: id, team_id: team_id, name: name}) do
    Repo.update_all(
      from(m in Made,
        where: is_nil(m.trigger_id) and m.team_id == ^team_id and m.name == ^name
      ),
      set: [trigger_id: id]
    )

    :ok
  end

  @doc "The sessions the next runs start from, as a query of ids, for the sweep."
  @spec heads() :: Ecto.Query.t()
  def heads do
    from(m in Made,
      where: not is_nil(m.trigger_id) and not is_nil(m.head_session_id),
      select: m.head_session_id
    )
  end
end
