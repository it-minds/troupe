defmodule Troupe.Worker.Artifacts do
  @moduledoc """
  Where `publish_artifact` sends what it publishes on a pod (#62): `session.artifact.publish`
  over the control link, naming the session and the agent and nothing about whose it is. The
  plane reads the owner off the session row, so a pod publishes only for the person whose
  session it holds, counted against the session's team. Files past what one message carries
  comfortably go to the object store first, by a handle `session.artifact.upload.begin` gives
  for the session's owner, as a daemon's go by `artifact.upload.begin`
  (`Troupe.Gateway.Artifacts.carried/2`): the pod reaches the store as it does to seal.

  Installed as `Troupe.Artifacts`'s host when the pod starts, beside the person's own memory
  (`Troupe.Worker.Connections`). A pod whose link is down has nowhere to send it, and the
  agent is told the plane could not be reached.
  """

  alias Troupe.Worker.Plane.Link

  @doc "Install this pod as where its sessions' artifacts, and their tools' views, go."
  @spec install() :: :ok
  def install do
    :ok = Troupe.Artifacts.install_files(&__MODULE__.files/1)
    :ok = Troupe.Artifacts.install_about(&__MODULE__.about/2)
    :ok = Troupe.Views.install(&__MODULE__.publish_view/2)
    :ok = Troupe.Artifacts.install_state(&__MODULE__.state/2)
    Troupe.Artifacts.install(&__MODULE__.publish/2)
  end

  @doc """
  An artifact's shared state for `artifact_state` in the session `ctx` names
  (`Troupe.Artifacts.state/2`): `session.artifact.state` over the control link, read with
  no document and saved with one. The plane answers as the session's owner; a stale version
  is `{:version_mismatch, row}`.
  """
  @spec state(map(), Troupe.Tool.Ctx.t()) :: {:ok, map()} | {:error, term()}
  def state(ask, ctx) do
    case request("session.artifact.state", Map.put(ask, "session_id", ctx.session_id)) do
      {:ok, row} ->
        {:ok, row}

      {:error, %Troupe.Protocol.Error{data: %{"reason" => "version_mismatch"} = row}} ->
        {:error, {:version_mismatch, Map.delete(row, "reason")}}

      {:error, %{"data" => %{"reason" => "version_mismatch"} = row}} ->
        {:error, {:version_mismatch, Map.delete(row, "reason")}}

      {:error, %Troupe.Protocol.Error{data: data, message: message}} ->
        {:error, reason(data, message)}

      {:error, %{"data" => %{"reason" => reason}}} when is_binary(reason) ->
        {:error, reason}

      {:error, _reason} ->
        {:error, "the plane could not be reached from this pod"}
    end
  end

  @doc """
  Keep a tool's view for the session `ctx` names (#1350): `session.view.publish` over the
  control link, with the page the pod read from the MCP server and the call's names. The
  plane binds it to the session and answers its `id` and `link`, or why not.
  """
  @spec publish_view(map(), Troupe.Tool.Ctx.t()) :: {:ok, map()} | {:error, String.t()}
  def publish_view(params, ctx) do
    case request("session.view.publish", Map.put(params, "session_id", ctx.session_id)) do
      {:ok, view} -> {:ok, view}
      {:error, %Troupe.Protocol.Error{data: data, message: message}} -> {:error, reason(data, message)}
      {:error, %{"data" => %{"reason" => reason}}} when is_binary(reason) -> {:error, reason}
      {:error, %{"message" => message}} -> {:error, "the plane refused it (#{message})"}
      {:error, _reason} -> {:error, "the plane could not be reached from this pod"}
    end
  end

  @doc """
  What the plane says of a publication before its gate asks (`Troupe.Artifacts.about/2`):
  `session.artifact.about` over the control link, naming the session and, for a new
  version, the artifact. The plane answers for the session's owner: who reads that artifact
  now, in words, or the teams granted the session's profile, which a new one is given by
  default. A link that is down, or a refusal, is nothing to say.
  """
  @spec about(map(), Troupe.Tool.Ctx.t()) :: {:ok, map()} | {:error, term()}
  def about(ask, ctx) do
    params =
      ask
      |> Map.take(["id"])
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.put("session_id", ctx.session_id)

    case request("session.artifact.about", params) do
      {:ok, about} when is_map(about) -> {:ok, about}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The files of one of a person's artifacts for a session on this pod (`fs.upload` with
  `artifact`, #920): `session.artifact.files` over the control link, naming the session and
  who asked. The plane reads the artifact as that person, only for someone who steers the
  session, and the bytes come down to this pod without passing through the person's client.
  """
  @spec files(map()) :: {:ok, map()} | {:error, term()}
  def files(ask) do
    params =
      %{
        "session_id" => ask["session_id"],
        "subject" => ask["subject"],
        "artifact" => ask["artifact"],
        "version" => ask["version"],
        "path" => ask["file"]
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    case request("session.artifact.files", params) do
      {:ok, answer} -> {:ok, answer}
      {:error, :no_link} -> {:error, "the plane could not be reached from this pod; try again later"}
      {:error, refused} -> {:error, refused}
    end
  end

  @doc "Send the artifact for the owner of the session `ctx` names; the plane's answer or its refusal."
  @spec publish(map(), Troupe.Tool.Ctx.t()) :: {:ok, map()} | {:error, String.t()}
  def publish(params, ctx) do
    params =
      params
      |> Map.take(~w(title kind visibility teams owner files id note thumbnail))
      |> Troupe.Gateway.Artifacts.own_only_new()
      |> Map.put("session_id", ctx.session_id)
      |> put_agent(ctx)

    # Past what one message of the link carries comfortably, the files go to the object store
    # by a handle the plane gives for the session's owner, as a daemon's do.
    begin =
      &request("session.artifact.upload.begin", %{"session_id" => ctx.session_id, "files" => &1})

    sent =
      with {:ok, params} <- Troupe.Gateway.Artifacts.carried(params, begin),
           do: request("session.artifact.publish", params)

    case sent do
      {:ok, artifact} ->
        {:ok, artifact}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, %Troupe.Protocol.Error{data: data, message: message}} ->
        {:error, reason(data, message)}

      {:error, %{"data" => %{"reason" => reason}}} when is_binary(reason) ->
        {:error, reason}

      {:error, %{"message" => message}} ->
        {:error, "the plane refused it (#{message})"}

      {:error, _reason} ->
        {:error, "the plane could not be reached from this pod; try again later"}
    end
  end

  defp put_agent(params, %{definition: %{name: name}}) when is_binary(name),
    do: Map.put(params, "agent", "agent:" <> name)

  defp put_agent(params, %{agent_path: [_ | _] = path}),
    do: Map.put(params, "agent", "agent:" <> List.last(path))

  defp put_agent(params, _ctx), do: params

  defp reason(%{"reason" => reason}, _message) when is_binary(reason), do: reason
  defp reason(%{reason: reason}, _message) when is_binary(reason), do: reason
  defp reason(_data, message), do: "the plane refused it (#{message})"

  defp request(method, params) do
    case Process.whereis(Link) do
      nil -> {:error, :no_link}
      link -> Link.request(link, method, params)
    end
  catch
    :exit, _gone -> {:error, :no_link}
  end
end
