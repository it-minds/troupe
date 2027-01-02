defmodule Troupe.Gateway.ChannelsTest do
  @moduledoc """
  A laptop's post to a channel (#1682): offered where the daemon is signed in to a plane
  that says it takes posts, sent as `channel.post`, and a refusal told as the plane wrote it.
  """

  use ExUnit.Case, async: false

  import Troupe.Eventually

  alias Troupe.Gateway.{Channels, FakePlane, Plane}

  setup do
    plane = FakePlane.serve()
    on_exit(fn -> Process.exit(plane.server, :normal) end)
    if Process.whereis(Plane) == nil, do: start_supervised!({Plane, []})
    on_exit(fn -> if Process.whereis(Plane), do: Plane.unlink() end)
    %{plane: plane}
  end

  defp link(plane, answer) do
    FakePlane.initialize_with(plane.state, {:ok, answer})

    :ok =
      Plane.link(%{
        "subject" => "ada@example.test",
        "plane_url" => plane.url,
        "plane_token" => "plane-token"
      })

    :ok = Plane.handshake(Plane, "0.70.0-beta")
  end

  @ctx %Troupe.Tool.Ctx{
    session_id: "s-laptop",
    agent_path: ["root"],
    call_id: "c1",
    workspace: ".",
    agent_pid: nil
  }
  @params %{"channel" => "finance", "text" => "done", "call_id" => "c1.x"}

  test "signed out there is nowhere to post" do
    Plane.unlink()
    refute Channels.ready?("s-laptop")
    assert Channels.post(@params, @ctx) == {:error, :signed_out}
  end

  test "a plane that takes no posts is not offered one", %{plane: plane} do
    link(plane, %{})
    refute Channels.ready?("s-laptop")
    assert {:error, sentence} = Channels.post(@params, @ctx)
    assert sentence =~ "does not take posts"
  end

  test "sends channel.post with the session, and says the plane's refusal", %{plane: plane} do
    link(plane, %{"capabilities" => %{"channel_post" => true}})
    eventually(fn -> Channels.ready?("s-laptop") end)

    assert {:ok, %{"posted" => true}} = Channels.post(@params, @ctx)

    assert {"channel.post", sent} = List.last(FakePlane.calls(plane.state))
    assert sent["session_id"] == "s-laptop" and sent["sensitive"] == false
    assert sent["agent"] == "agent:root" and sent["text"] == "done"

    assert Channels.post(%{@params | "channel" => "closed"}, @ctx) ==
             {:error, "no channel named closed takes posts"}
  end
end
