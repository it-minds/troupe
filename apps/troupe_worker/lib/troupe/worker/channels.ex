defmodule Troupe.Worker.Channels do
  @moduledoc """
  An agent's post to a chat channel (`post_to_channel`, #1682) from a session on this pod:
  sent to the plane over the control link as `session.channel.post`, naming the session and
  nothing about whose it is, with the session's sensitive mark as this pod has it. The
  plane reads the owner and the team off the session's row and makes every check.

  Installed as `Troupe.Channels`' host when the pod starts, beside artifacts
  (`Troupe.Worker.Connections`).
  """

  alias Troupe.Session.Sensitive
  alias Troupe.Worker.{Plane.Link, Sessions}

  # Longer than the plane gives the chat tool to answer.
  @timeout 20_000

  @doc "Install this pod as where its sessions' posts go."
  @spec install() :: :ok
  def install, do: Troupe.Channels.install(&__MODULE__.post/2)

  @doc "Send one post to the plane and answer what it says."
  @spec post(map(), Troupe.Tool.Ctx.t()) :: {:ok, map()} | {:error, String.t()}
  def post(params, ctx) do
    params
    |> Map.take(~w(channel text title call_id))
    |> Map.merge(%{
      "session_id" => ctx.session_id,
      "agent" => agent(ctx),
      "sensitive" => Sensitive.mark_of(ctx.session_id) != nil
    })
    |> at_epoch(Sessions.epoch(ctx.session_id))
    |> request()
    |> case do
      {:ok, posted} ->
        {:ok, posted}

      {:error, %Troupe.Protocol.Error{data: data, message: message}} ->
        {:error, said(data, message)}

      {:error, %{"data" => %{"reason" => reason}}} when is_binary(reason) ->
        {:error, reason}

      {:error, %{"message" => message}} ->
        {:error, "the plane refused it (#{message})"}

      {:error, _unreachable} ->
        {:error, "the plane could not be reached from this pod"}
    end
  end

  defp agent(%{definition: %{name: name}}) when is_binary(name), do: "agent:" <> name
  defp agent(%{agent_path: path}), do: "agent:" <> (List.last(path) || "root")

  defp at_epoch(params, nil), do: params
  defp at_epoch(params, epoch), do: Map.put(params, "epoch", epoch)

  defp said(%{reason: reason}, _message) when is_binary(reason), do: reason
  defp said(%{"reason" => reason}, _message) when is_binary(reason), do: reason
  defp said(_data, message), do: "the plane refused it (#{message})"

  defp request(params) do
    case Process.whereis(Link) do
      nil -> {:error, :no_link}
      link -> Link.request(link, "session.channel.post", params, @timeout)
    end
  catch
    :exit, _gone -> {:error, :no_link}
  end
end
