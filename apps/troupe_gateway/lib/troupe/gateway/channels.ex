defmodule Troupe.Gateway.Channels do
  @moduledoc """
  An agent's post to a chat channel (`post_to_channel`, #1682) from a session on this
  machine: sent to the plane as `channel.post` with this daemon's sign-in, with the
  session's sensitive mark. The plane makes every check. Offered where this daemon is
  signed in to a plane that says it takes posts, and never for a session under Local only.

  Installed as `Troupe.Channels`' host when the daemon starts.
  """

  alias Troupe.Gateway.{LocalOnly, Memory, Plane, Sensitive}

  @doc "Install this daemon as where its sessions' posts go."
  @spec install() :: :ok
  def install, do: Troupe.Channels.install(&__MODULE__.post/2, ready: &__MODULE__.ready?/1)

  @doc "Whether a session here can post now."
  @spec ready?(String.t() | nil) :: boolean()
  def ready?(session_id) do
    not LocalOnly.session?(session_id) and Plane.linked?() and Plane.takes_posts?()
  catch
    # No plane process (a daemon still starting): nowhere to post to yet.
    :exit, _reason -> false
  end

  @doc "Send one post to the plane and answer what it says."
  @spec post(map(), Troupe.Tool.Ctx.t()) :: {:ok, map()} | {:error, :signed_out | String.t()}
  def post(params, ctx) do
    cond do
      LocalOnly.session?(ctx.session_id) ->
        {:error, "this session is under Local only, so nothing of it is posted"}

      not (is_binary(Plane.url()) and Plane.linked?()) ->
        {:error, :signed_out}

      not Plane.takes_posts?() ->
        {:error, "the plane this machine is signed in to does not take posts"}

      true ->
        send_post(params, ctx)
    end
  end

  defp send_post(params, ctx) do
    params =
      params
      |> Map.take(~w(channel text title call_id))
      |> Map.merge(%{
        "session_id" => ctx.session_id,
        "agent" => agent(ctx),
        "sensitive" => Sensitive.mark_of(ctx.session_id) != nil
      })

    case Plane.call("channel.post", params) do
      {:ok, posted} ->
        {:ok, posted}

      {:error, :unlinked} ->
        {:error, :signed_out}

      {:error, {:rpc, %{"data" => %{"reason" => reason}}}} when is_binary(reason) ->
        {:error, reason}

      {:error, reason} ->
        {:error, Memory.sentence(reason)}
    end
  end

  defp agent(%{definition: %{name: name}}) when is_binary(name), do: "agent:" <> name
  defp agent(%{agent_path: path}), do: "agent:" <> (List.last(path) || "root")
end
