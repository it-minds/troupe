defmodule Troupe.Tools.PostToChannel do
  @moduledoc """
  Posts plain text to a chat channel an administrator marked as accepting content (#1682),
  by the channel's name: the address and key stay on the plane, which decides whether this
  session may post there, never a sensitive one unless the channel is marked for that too.

  Asked by default, because what it posts is read by people who were not in this session; a
  rule may allow one channel by name, `post_to_channel(finance)`. The description is fixed
  and lists no channels: which ones there are may change during a session, and a refusal
  names them.

  Offered only where the host installed somewhere for it to go (`Troupe.Channels`) and says
  the session can post now.
  """

  @behaviour Troupe.Tool

  alias Troupe.{Channels, Tool}

  @impl Troupe.Tool
  def name, do: "post_to_channel"

  @impl Troupe.Tool
  def description do
    """
    Post a message to a chat channel, by the name an administrator gave it, for the people who read that channel. Use it only when the person or your task asks for a post. The text is plain: markup shows as written. At most 3,000 characters, and it is never cut: shorten it yourself. A title of at most 150 characters is optional. A channel that takes no posts from this session is refused, naming those that do. One call posts once; nothing is retried.
    """
    |> String.trim()
  end

  @impl Troupe.Tool
  def schema do
    %{
      "type" => "object",
      "properties" => %{
        "channel" => %{"type" => "string", "description" => "The channel's name."},
        "text" => %{"type" => "string", "description" => "What to post, as plain text."},
        "title" => %{"type" => "string", "description" => "Optional: the message's title."}
      },
      "required" => ["channel", "text"]
    }
  end

  # Asked, because what it posts is read by people who were not in this session.
  @impl Troupe.Tool
  def default_permission, do: :ask

  @impl Troupe.Tool
  def available?(session_id), do: Channels.reachable?(session_id)

  @impl Troupe.Tool
  def run(args, ctx) do
    with {:ok, channel} <- Tool.fetch_string(args, "channel"),
         {:ok, text} <- Tool.fetch_string(args, "text") do
      params =
        %{"channel" => channel, "text" => text, "title" => title(args["title"])}
        |> Map.reject(fn {_key, value} -> is_nil(value) end)
        |> Map.put("call_id", call_id(ctx, channel, text, args["title"]))

      answer(Channels.post(params, ctx), channel)
    end
  end

  # The call's id with a digest of what it says, so a model that gives two calls one id
  # posts both, and one call arriving twice is still one.
  defp call_id(ctx, channel, text, title) do
    said = :erlang.term_to_binary({ctx.agent_path, channel, text, title(title)})
    digest = :sha256 |> :crypto.hash(said) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    "#{ctx.call_id}.#{digest}"
  end

  defp title(title) when is_binary(title) and title != "", do: title
  defp title(_none), do: nil

  defp answer({:ok, %{"repeated" => true}}, channel), do: {:ok, "already posted to #{channel}"}
  defp answer({:ok, _posted}, channel), do: {:ok, "posted to #{channel}"}

  defp answer({:error, :signed_out}, _channel),
    do:
      {:error,
       "this session's person is not signed in to a Troupe plane here, so there is nowhere to post"}

  defp answer({:error, reason}, _channel) when is_binary(reason), do: {:error, reason}

  defp answer({:error, reason}, _channel),
    do: {:error, "the plane could not be asked: #{inspect(reason)}"}
end
