defmodule Troupe.EffortClientTest do
  @moduledoc """
  The session's reasoning effort and temperature from the client's side. `/effort` and
  `/temperature` set, show and drop them through the harness's `session.effort.*` methods,
  on a laptop's session and on a pod's alike; the choice is the harness's, written as
  `session_effort_changed`, and the transcript says what moved.
  """

  use ExUnit.Case, async: false

  import Troupe.RemoteHelpers
  import Troupe.TestHelpers
  import Troupe.TUIHelpers

  alias Troupe.Client
  alias Troupe.FakeRemote

  test "the client sets and reads them, and each change arrives as an event" do
    {sid, _, _} = start_session!(script: [])
    assert {:ok, %{"effort" => %{"chosen" => nil}}} = Client.effort(sid)

    assert :ok = Client.set_effort(sid, %{effort: "high"})
    set = await_event("root", :effort_changed)
    assert set.data == %{effort: "high", temperature: nil}
    assert {:ok, %{"effort" => %{"chosen" => "high"}}} = Client.effort(sid)

    assert {:error, "The reasoning effort is one of " <> _} =
             Client.set_effort(sid, %{effort: "turbo"})
  end

  test "/effort and /temperature set them, show them, and say a refusal's sentence" do
    {sid, _, _} = start_session!(script: [])
    {pid, session} = start_tui(sid)

    enter = fn line ->
      type(pid, line)
      press(pid, "enter")
    end

    text = fn -> pid |> screen(session) |> Enum.join("\n") end

    enter.("/effort high")
    await_event("root", :effort_changed)
    eventually(fn -> text.() =~ "Reasoning effort is now high." end)

    enter.("/effort")
    eventually(fn -> text.() =~ "Reasoning effort is high, set in this session." end)

    enter.("/effort default")
    eventually(fn -> text.() =~ "Reasoning effort is the model's default again." end)

    enter.("/temperature 0.2")
    eventually(fn -> text.() =~ "Temperature is now 0.2." end)

    enter.("/temperature")
    eventually(fn -> text.() =~ "Temperature is 0.2, set in this session." end)

    enter.("/effort turbo")
    eventually(fn -> text.() =~ "The reasoning effort is one of" end)

    enter.("/temperature warm")
    eventually(fn -> text.() =~ "/temperature [0..1|off]" end)
  end

  @tag :remote
  test "a pod's session is asked the same two methods" do
    session =
      FakeRemote.session(
        id: "s-pod",
        profile: "build",
        title: "on a pod",
        events: [%{"type" => "llm_response", "data" => FakeRemote.said("first line")}]
      )

    {remote, url} = start_remote!(sessions: [session])
    sid = attach!(connect!(remote, url), "s-pod")

    assert {:ok, %{"effort" => %{"value" => "medium"}}} = Client.effort(sid)
    assert :ok = Client.set_effort(sid, %{effort: nil, temperature: 0.2})

    assert Enum.any?(
             FakeRemote.calls(remote),
             &match?(
               {"session.effort.set",
                %{"session_id" => "s-pod", "effort" => nil, "temperature" => 0.2}},
               &1
             )
           )
  end
end
