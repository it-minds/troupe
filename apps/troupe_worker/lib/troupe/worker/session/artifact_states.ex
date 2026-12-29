defmodule Troupe.Worker.Session.ArtifactStates do
  @moduledoc """
  The shared state of each artifact a session published (#1489), laid into its workspace at
  every wake as the plane sent it with the activation: `.troupe/artifacts/<id>/state.json`,
  one file per artifact, the plane's row as JSON (`artifact`, `title`, `document`, `version`,
  `updated_by`, `updated_at`).

  The plane's copy, never the source: each wake writes every file again from what the plane
  holds and removes the file of an artifact it no longer sends, so what a page's readers
  saved since the last run is what the agent reads, a trigger's run included, without a call.
  Writing the file changes nothing on the plane; the agent saves with `artifact_state`.
  Nothing of it reaches the model until the agent reads the file or calls the tool.
  """

  require Logger

  @dir [".troupe", "artifacts"]
  @file_name "state.json"

  @doc "Where artifact `id`'s state is laid under workspace `root`."
  @spec path(Path.t(), String.t()) :: Path.t()
  def path(root, id), do: Path.join([root | @dir] ++ [id, @file_name])

  @doc """
  Write `states` (the activation's `artifact_states`) under `root`, and remove the state file
  of every artifact not among them. A state that cannot be written is logged and left: the
  agent can still call the tool.
  """
  @spec lay_down(Path.t(), term()) :: :ok
  def lay_down(root, states) when is_binary(root) do
    states = Enum.filter(List.wrap(states), &laid?/1)
    keep = MapSet.new(states, & &1["artifact"])

    for stale <- Path.wildcard(Path.join([root | @dir] ++ ["*", @file_name])),
        not MapSet.member?(keep, stale |> Path.dirname() |> Path.basename()),
        do: File.rm(stale)

    for state <- states do
      with {:ok, json} <- encode(state),
           :ok <- Troupe.Paths.write_atomic(path(root, state["artifact"]), json) do
        :ok
      else
        {:error, reason} ->
          Logger.warning(
            "troupe worker: artifact #{state["artifact"]}'s state not laid down: #{inspect(reason)}"
          )
      end
    end

    :ok
  end

  # Only the kind of failure is named: the exception carries the value that would not
  # encode, which is what a page's readers saved.
  defp encode(state) do
    case Jason.encode(state, pretty: true) do
      {:ok, json} -> {:ok, json}
      {:error, %kind{}} -> {:error, {:not_json, kind}}
    end
  end

  # An artifact's id names a directory of its own and nothing above it.
  defp laid?(%{"artifact" => id}) when is_binary(id),
    do: Regex.match?(~r/\A[A-Za-z0-9_-]{1,100}\z/, id)

  defp laid?(_state), do: false
end
