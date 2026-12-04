defmodule Troupe.ToolViewTest do
  @moduledoc """
  A call's view in the terminal (root #1350): a terminal frames no page, so a call whose
  event carries a view shows the text it answered and then a line with the view's link, which
  opens it in the console; one whose view was not kept says why. Against `FakeRemote`.
  """

  use ExUnit.Case, async: false

  import Troupe.RemoteHelpers
  import Troupe.TestHelpers
  import Troupe.TUIHelpers

  alias Troupe.FakeRemote
  alias Troupe.Remote.Translate

  @link "https://plane.example.test/console#/views/vw_1"

  defp call(id, extra) do
    [
      %{
        "type" => "tool_call_started",
        "data" => %{"call_id" => id, "name" => "mcp.stub.greet", "args" => %{"name" => "Ada"}}
      },
      %{
        "type" => "tool_call_completed",
        "data" =>
          Map.merge(
            %{
              "call_id" => id,
              "name" => "mcp.stub.greet",
              "ok" => true,
              "content" => "Hello, Ada!"
            },
            extra
          )
      }
    ]
  end

  defp completed(events) do
    {translated, _memory} =
      Enum.flat_map_reduce(events, Translate.memory(), &Translate.durable("s-1", &1, &2))

    for %{type: :tool_call_completed, data: d} <- translated, do: d
  end

  test "a call's view is its link; one not kept says why; a call with none says nothing of one" do
    view = %{"view" => %{"id" => "vw_1", "server" => "stub", "link" => @link, "blocked" => []}}
    assert [%{content: "Hello, Ada!", view: "Its view: " <> @link}] = completed(call("c1", view))

    error = %{
      "view_error" =>
        "the view was not kept: an administrator has switched artifacts off on this plane"
    }

    assert [
             %{
               view:
                 "The view was not kept: an administrator has switched artifacts off on this plane."
             }
           ] =
             completed(call("c2", error))

    assert [%{view: nil}] = completed(call("c3", %{}))
  end

  test "the window shows the call's text and then its view's link" do
    view = %{"view" => %{"id" => "vw_1", "server" => "stub", "link" => @link, "blocked" => []}}

    events =
      call("c1", view) ++ [%{"type" => "llm_response", "data" => FakeRemote.said("Greeted.")}]

    session = FakeRemote.session(id: "s-view", profile: "build", team: "eng", events: events)
    {remote, url} = start_remote!(sessions: [session])
    sid = attach!(connect!(remote, url), "s-view")
    {pid, screen} = start_tui(sid)
    eventually(fn -> screen_text(pid, screen) =~ "Greeted." end)
    press(pid, "1")
    press(pid, "e")
    eventually(fn -> screen_text(pid, screen) =~ "Its view: " <> @link end)
    assert screen_text(pid, screen) =~ "Hello, Ada!"
  end
end
