defmodule Troupe.Channels do
  @moduledoc """
  Where `post_to_channel` sends what an agent posts (#1682): the plane, which holds each
  channel's address and key and decides whether this session may post to it.

  A function the host installs, as `Troupe.Artifacts`' is, because reaching the plane is not
  `troupe_core`'s to know: a laptop's daemon sends it as `channel.post` with its person's
  sign-in, and a pod as `session.channel.post` over its control link, where the plane reads
  whose it is off the session. Installing it is also what gives a session the tool.

  What is sent is the channel's name, the text, a title where one was given, and the call's
  own id, by which the plane posts at most once however often the call arrives.
  """

  @typedoc "The plane's answer: `posted`, the `channel`, and `repeated` for a call it had posted."
  @type posted :: %{String.t() => term()}

  @doc """
  Post `params` for the session's person. `{:error, :signed_out}` where this host has no
  plane to send it to; `{:error, sentence}` where the plane refused it or the post failed.
  """
  @spec post(map(), Troupe.Tool.Ctx.t()) :: {:ok, posted()} | {:error, :signed_out | String.t()}
  def post(params, ctx) when is_map(params) do
    case Application.get_env(:troupe_core, :channels) do
      fun when is_function(fun, 2) -> fun.(params, ctx)
      _none -> {:error, :signed_out}
    end
  end

  @doc "Whether this session can post now: a host installed a way, and says it is ready."
  @spec reachable?(String.t() | nil) :: boolean()
  def reachable?(session_id) do
    is_function(Application.get_env(:troupe_core, :channels), 2) and ready?(session_id)
  end

  defp ready?(session_id) do
    case Application.get_env(:troupe_core, :channels_ready) do
      fun when is_function(fun, 1) -> fun.(session_id) == true
      _none -> true
    end
  end

  @doc """
  Install `fun` as where posts go, and give the host's sessions `post_to_channel`. `ready:`
  is how the host says whether a session can post now; without one it always can, as a
  pod's session can.
  """
  @spec install((map(), Troupe.Tool.Ctx.t() -> {:ok, posted()} | {:error, term()}), keyword()) ::
          :ok
  def install(fun, opts \\ []) when is_function(fun, 2) do
    case Keyword.get(opts, :ready) do
      ready when is_function(ready, 1) ->
        Application.put_env(:troupe_core, :channels_ready, ready)

      nil ->
        Application.delete_env(:troupe_core, :channels_ready)
    end

    Application.put_env(:troupe_core, :channels, fun)
    tools = Application.get_env(:troupe_core, :extra_tools, [])

    unless Troupe.Tools.PostToChannel in tools,
      do: Application.put_env(:troupe_core, :extra_tools, tools ++ [Troupe.Tools.PostToChannel])

    :ok
  end

  @doc "Take the host away again, and the tool with it: for a test that installed one."
  @spec uninstall() :: :ok
  def uninstall do
    Application.delete_env(:troupe_core, :channels)
    Application.delete_env(:troupe_core, :channels_ready)
    tools = Application.get_env(:troupe_core, :extra_tools, [])
    Application.put_env(:troupe_core, :extra_tools, tools -- [Troupe.Tools.PostToChannel])
  end
end
