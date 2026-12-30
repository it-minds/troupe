defmodule Troupe.Plane.Triggers.Chain do
  @moduledoc """
  Where a rerun's next run starts from, and the one place that reads and moves it.

  A run starts on a copy of the files the last run that published left when it went to
  sleep, and the first on the files of the session the yes was said in. The head is a session
  id and an archive seq on the plane's row of the yes (`Troupe.Plane.Proposals.Made`), which
  goes when the trigger goes. It is run state: in no revision, no `Trigger` resource and no
  repository. On a plane whose repository holds the triggers the row waits under the team and
  the trigger's name, and counts for nothing until a commit makes the trigger.

  A rerun turned on before there were heads has none. Until a run of it publishes and gives it
  one, it starts from the newest files of the session it was turned on in, and empty where
  that session is erased or holds none.
  """

  import Ecto.Query

  alias Troupe.ObjectStore
  alias Troupe.Plane.Proposals.Made
  alias Troupe.Plane.{Repo, Sessions}
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Triggers.{Run, Trigger}
  alias Troupe.Protocol.Error
  alias Troupe.Sessions.Storage

  @gone "the session its files come from was erased; remove this rerun and turn it on again " <>
          "from a session that has them"

  @doc "Whether a yes made the trigger: a rerun of a session, not a prompt."
  @spec made?(Trigger.t()) :: boolean()
  def made?(%Trigger{id: id}), do: Repo.exists?(from(m in Made, where: m.trigger_id == ^id))

  @doc """
  The session and archive the next run starts from, as a list says it, or nil where it starts
  empty: a prompt, or a rerun with no head whose session has no files left.
  """
  @spec next(Made.t() | nil) :: {String.t(), non_neg_integer()} | nil
  def next(%Made{head_session_id: session, head_seq: seq}) when is_binary(session),
    do: {session, seq}

  def next(%Made{} = made) do
    case origin(made) do
      {:ok, %{session: session, seq: seq}} -> {session.id, seq}
      _none -> nil
    end
  end

  def next(nil), do: nil

  @doc "The session and archive the next run of a trigger starts from, as `next/1` says them."
  @spec head(Trigger.t()) :: {String.t(), non_neg_integer()} | nil
  def head(%Trigger{id: id}), do: next(Repo.get_by(Made, trigger_id: id))

  @doc "What a run's create takes to start from, or why it cannot be used."
  @spec source(Trigger.t()) ::
          {:ok, nil | %{session: Session.t(), seq: non_neg_integer()}} | {:error, Error.t()}
  def source(%Trigger{id: id}) do
    case Repo.get_by(Made, trigger_id: id) do
      %Made{head_session_id: session_id, head_seq: seq} when is_binary(session_id) ->
        case kept(session_id) do
          %Session{} = session -> {:ok, %{session: session, seq: seq}}
          nil -> {:error, Error.new(:conflict, %{reason: @gone})}
        end

      %Made{} = made ->
        origin(made)

      nil ->
        {:ok, nil}
    end
  end

  # The newest files of the session a headless rerun was turned on in. None where the session
  # is gone or never stored any: it never had a chain to lose.
  defp origin(%Made{session_id: session_id}) when is_binary(session_id) do
    with %Session{} = session <- kept(session_id),
         {:ok, {seq, _extension}} <-
           Storage.workspace_at(ObjectStore.from_env(), session_id, nil) do
      {:ok, %{session: session, seq: seq}}
    else
      {:error, _reason} ->
        {:error,
         Error.new(:unavailable, %{reason: "the session's files could not be read; try again"})}

      _none ->
        {:ok, nil}
    end
  end

  defp origin(%Made{}), do: {:ok, nil}

  defp kept(session_id) do
    case Sessions.get(session_id) do
      %Session{state: state} = session when state not in ["erased", "erasure_pending"] -> session
      _gone -> nil
    end
  end

  @doc "A run's session went to sleep: where the run published since the head did, or there is none, the head is this session now."
  @spec asleep(String.t(), term(), term()) :: :ok
  def asleep(session_id, seq, epoch) when is_integer(seq) do
    with %Session{trigger_id: trigger_id, run_id: run_id} = session
         when is_binary(trigger_id) and is_binary(run_id) <- Sessions.get(session_id),
         true <- is_nil(epoch) or epoch == session.epoch,
         %Run{published_at: %DateTime{} = published} <- Repo.get(Run, run_id) do
      Repo.update_all(
        from(m in Made,
          where:
            m.trigger_id == ^trigger_id and
              (is_nil(m.head_session_id) or m.head_published_at < ^published)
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
      where: not is_nil(m.trigger_id) and not is_nil(coalesce(m.head_session_id, m.session_id)),
      select: coalesce(m.head_session_id, m.session_id)
    )
  end
end
