defmodule Troupe.Tools.PostToChannelTest do
  @moduledoc """
  `post_to_channel` (#1682): offered only where a host installed a way and says it is
  ready, asked by default, a short fixed description, and one id per call and text.
  """

  use ExUnit.Case, async: false

  alias Troupe.Tool.Ctx
  alias Troupe.Tools.PostToChannel

  setup do
    tools = Application.get_env(:troupe_core, :extra_tools)
    channels = Application.get_env(:troupe_core, :channels)
    ready = Application.get_env(:troupe_core, :channels_ready)

    on_exit(fn ->
      restore(:extra_tools, tools)
      restore(:channels, channels)
      restore(:channels_ready, ready)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:troupe_core, key)
  defp restore(key, value), do: Application.put_env(:troupe_core, key, value)

  defp install(opts \\ []) do
    test = self()

    Troupe.Channels.install(
      fn params, _ctx ->
        send(test, {:post, params})
        {:ok, %{"posted" => true, "channel" => params["channel"]}}
      end,
      opts
    )
  end

  defp ctx(call_id),
    do: %Ctx{
      session_id: "s-1",
      agent_path: ["root"],
      call_id: call_id,
      workspace: ".",
      agent_pid: self()
    }

  test "is offered only where installed and ready, asks, and says little" do
    Troupe.Channels.uninstall()
    refute PostToChannel.available?("s-1")

    install(ready: fn "s-1" -> false end)
    refute PostToChannel.available?("s-1")

    install()
    assert PostToChannel.available?("s-1")
    assert PostToChannel.default_permission() == :ask
    assert length(String.split(PostToChannel.description())) < 120
  end

  test "sends one id per call and text, so two calls sharing an id post both" do
    install()
    args = %{"channel" => "finance", "text" => "done"}

    assert PostToChannel.run(args, ctx("c1")) == {:ok, "posted to finance"}
    assert_received {:post, %{"call_id" => first, "text" => "done"} = sent}
    refute Map.has_key?(sent, "title")

    PostToChannel.run(args, ctx("c1"))
    assert_received {:post, %{"call_id" => ^first}}

    PostToChannel.run(%{args | "text" => "more"}, ctx("c1"))
    assert_received {:post, %{"call_id" => other}}
    assert other != first
  end

  test "says why it did not post" do
    Troupe.Channels.uninstall()

    assert {:error, sentence} = PostToChannel.run(%{"channel" => "f", "text" => "x"}, ctx("c"))
    assert sentence =~ "not signed in to a Troupe plane"
  end
end
