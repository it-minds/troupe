defmodule Troupe.Worker.ChannelsTest do
  @moduledoc """
  A pod's post to a channel (#1682): sent over the control link naming the session and
  nothing about whose it is, and the plane's refusal told as it wrote it.
  """

  use ExUnit.Case, async: false

  alias Troupe.Worker.Channels

  defmodule FakeLink do
    @moduledoc false
    use GenServer

    def start_link(test),
      do: GenServer.start_link(__MODULE__, test, name: Troupe.Worker.Plane.Link)

    @impl GenServer
    def init(test), do: {:ok, test}

    @impl GenServer
    def handle_call({:request, method, params}, _from, test) do
      send(test, {:sent, method, params})

      case params["channel"] do
        "closed" ->
          {:reply, {:error, %{"data" => %{"reason" => "no channel named closed takes posts"}}},
           test}

        channel ->
          {:reply, {:ok, %{"posted" => true, "channel" => channel}}, test}
      end
    end
  end

  @ctx %Troupe.Tool.Ctx{
    session_id: "s-pod",
    agent_path: ["root"],
    call_id: "c1",
    workspace: ".",
    agent_pid: nil
  }
  @params %{"channel" => "finance", "text" => "done", "call_id" => "c1.x", "extra" => "no"}

  setup do
    if Process.whereis(Troupe.Worker.Session.Registry) == nil,
      do: start_supervised!({Registry, keys: :unique, name: Troupe.Worker.Session.Registry})

    :ok
  end

  test "sends the session, the text and the pod's word on sensitivity, and no owner" do
    start_supervised!({FakeLink, self()})

    assert {:ok, %{"posted" => true}} = Channels.post(@params, @ctx)
    assert_received {:sent, "session.channel.post", params}

    assert params == %{
             "session_id" => "s-pod",
             "agent" => "agent:root",
             "channel" => "finance",
             "text" => "done",
             "call_id" => "c1.x",
             "sensitive" => false
           }

    assert Channels.post(%{@params | "channel" => "closed"}, @ctx) ==
             {:error, "no channel named closed takes posts"}
  end

  test "with no link says the plane could not be reached" do
    assert Process.whereis(Troupe.Worker.Plane.Link) == nil
    assert {:error, "the plane could not be reached from this pod"} = Channels.post(@params, @ctx)
  end
end
