defmodule Troupe.Plane.Artifacts.States do
  @moduledoc """
  An artifact's shared state document (#1489): one JSON document per artifact, kept beside
  its versions, that its page saves and everyone who opens the artifact reads.

  **What it is.** Any JSON value but `null`, at most #{div(256 * 1024, 1024)} KiB encoded, with
  a `version` the plane sets (1 at the first save, one more at each), who saved it last and
  when. It belongs to the artifact, not to a version: every version's page reads the same
  document, a republish leaves it alone, and a save makes no version and changes no hash. It
  goes with the artifact (a delete, a takedown, retention, an erased session's artifacts),
  as its row's foreign key says.

  **Who.** Whoever may open the artifact reads it and saves it: its readers set as
  `Artifacts.visible/3` reads it at every call, a sensitive artifact's included, since a
  save shares it with nobody new. Every save is audited as `artifact.state.put` with its
  size and the version it made, never the document.

  **Compare-and-set.** A save names the `version` it was made over (0 where there was none
  yet). Any other is refused as `conflict` with `reason: "version_mismatch"` and the current
  row beside it, so the writer applies its change to that and saves again; two saves at once
  cannot both land on the same version.

  **Where it is read.** The plane's methods (`artifact.state.get`, `artifact.state.put`),
  a pod's agent's tool over the control link, the artifacts host's `/_state` under a page's
  key, and a session's wake, which lays the state of each artifact the session published into
  its workspace (`of_session/1`).
  """

  import Ecto.Query

  alias Troupe.Plane.Artifacts.{Artifact, State}
  alias Troupe.Plane.{Audit, Names, Repo}
  alias Troupe.Plane.Identity.User
  alias Troupe.Protocol.Error

  @max_bytes 256 * 1024
  # What a wake lays down at most, the newest saved first: the rest are read with the tool.
  @wake_bytes 2 * 1024 * 1024

  @doc "The largest document, in bytes of its JSON."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "`artifact`'s state as the methods answer it: `document` `nil` and `version` 0 where none was saved."
  @spec get(Artifact.t()) :: map()
  def get(%Artifact{id: id}), do: json(id, Repo.get(State, id))

  @doc """
  Save `document` over `version` for `artifact`, as `user`: the new row, or `conflict` with
  `reason: "version_mismatch"` and the row as it is now, or `invalid_params` for a document
  that is `null`, not JSON or too large, and a version that is not a whole number.
  """
  @spec put(Artifact.t(), User.t(), term(), term()) :: {:ok, map()} | {:error, Error.t()}
  def put(%Artifact{id: id}, %User{} = user, document, version) do
    with {:ok, version} <- version(version),
         {:ok, text} <- document(document) do
      now = DateTime.utc_now()
      bytes = byte_size(text)

      row = %{
        document: text,
        bytes: bytes,
        version: version + 1,
        updated_by: user.subject,
        updated_at: now
      }

      if saved?(id, version, row) do
        {:ok, _event} =
          Audit.record(user.subject, "artifact.state.put", id, %{
            "bytes" => bytes,
            "version" => version + 1
          })

        {:ok, json(id, struct(State, Map.put(row, :artifact_id, id)))}
      else
        {:error, Error.new(:conflict, Map.put(get_by_id(id), "reason", "version_mismatch"))}
      end
    end
  end

  # One statement each way, so a save between another's read and its write is never lost:
  # the first save inserts where no row is, every later one updates only the version it read.
  defp saved?(id, 0, row) do
    {count, _} =
      Repo.insert_all(State, [Map.put(row, :artifact_id, id)],
        on_conflict: :nothing,
        conflict_target: :artifact_id
      )

    count == 1
  end

  defp saved?(id, version, row) do
    {count, _} =
      from(s in State, where: s.artifact_id == ^id and s.version == ^version)
      |> Repo.update_all(set: Map.to_list(row))

    count == 1
  end

  defp get_by_id(id), do: json(id, Repo.get(State, id))

  @doc """
  The state of each artifact published from session `session_id` that has one, for its
  wake: `{artifact, title, document, version, updated_by, updated_at}`, the newest saved
  first, as many as fit in #{div(@wake_bytes, 1024 * 1024)} MiB together.
  """
  @spec of_session(String.t()) :: [map()]
  def of_session(session_id) when is_binary(session_id) do
    from(s in State,
      join: a in Artifact,
      on: a.id == s.artifact_id,
      where: fragment("?->>'session_id'", a.origin) == ^session_id,
      order_by: [desc: s.updated_at],
      select: {s, a.title}
    )
    |> Repo.all()
    |> Enum.reduce_while({[], 0}, fn {state, title}, {kept, bytes} ->
      if bytes + state.bytes > @wake_bytes,
        do: {:halt, {kept, bytes}},
        else: {:cont, {[{state, title} | kept], bytes + state.bytes}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.map(fn {state, title} ->
      state.artifact_id |> json(state) |> Map.put("title", title)
    end)
  end

  def of_session(_session_id), do: []

  # -- the answer -------------------------------------------------------------------

  defp json(id, nil),
    do: %{
      "artifact" => id,
      "document" => nil,
      "version" => 0,
      "updated_by" => nil,
      "updated_at" => nil
    }

  defp json(id, %State{} = state) do
    names = Names.of([state.updated_by])

    %{
      "artifact" => id,
      "document" => Jason.decode!(state.document),
      "version" => state.version,
      "updated_by" => %{
        "subject" => state.updated_by,
        "display_name" => Map.get(names, state.updated_by)
      },
      "updated_at" => state.updated_at
    }
  end

  # -- checks -----------------------------------------------------------------------

  defp version(n) when is_integer(n) and n >= 0, do: {:ok, n}

  defp version(_other),
    do:
      {:error,
       invalid(
         "version",
         "version is the state's version the save was made over, 0 where there was none"
       )}

  defp document(nil),
    do: {:error, invalid("document", "document is the state to keep, any JSON value but null")}

  defp document(document) do
    case Jason.encode(document) do
      {:ok, text} when byte_size(text) <= @max_bytes ->
        {:ok, text}

      {:ok, text} ->
        {:error,
         invalid(
           "document",
           "an artifact's state is at most #{div(@max_bytes, 1024)} KiB of JSON; this one is #{div(byte_size(text) + 1023, 1024)} KiB"
         )}

      {:error, _} ->
        {:error, invalid("document", "document is the state to keep, as JSON")}
    end
  end

  defp invalid(field, reason), do: Error.new(:invalid_params, %{field: field, reason: reason})
end
