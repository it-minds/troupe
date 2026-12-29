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
  alias Troupe.UI.TUI.Model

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

  test "a saved call says where, and its approval too, with no Always allow" do
    save = %{"path" => "data/orders.csv", "asks" => ["mcp.sales.orders", "write_file"]}

    events = [
      %{
        "type" => "tool_call_started",
        "data" => %{"call_id" => "c1", "name" => "mcp.sales.orders", "args" => %{}}
      },
      %{
        "type" => "tool_call_completed",
        "data" => %{
          "call_id" => "c1",
          "name" => "mcp.sales.orders",
          "ok" => true,
          "content" => "Saved the answer to data/orders.csv: 2 lines, 9 bytes.",
          "saved" => %{"path" => "data/orders.csv", "bytes" => 90_214, "lines" => 2}
        }
      },
      %{
        "type" => "tool_call_started",
        "data" => %{"call_id" => "c2", "name" => "mcp.sales.orders", "args" => %{}}
      },
      %{
        "type" => "approval_requested",
        "data" => %{
          "call_id" => "c2",
          "tool" => "mcp.sales.orders",
          "args" => %{},
          "agent_path" => ["root"],
          "save" => save
        }
      }
    ]

    session = FakeRemote.session(id: "s-save", profile: "build", team: "eng", events: events)

    {remote, url} =
      start_remote!(sessions: [session], capabilities: %{"approval_allow_always" => true})

    sid = attach!(connect!(remote, url), "s-save")
    {pid, screen} = start_tui(sid)
    eventually(fn -> Model.always_allow?(user_state(pid).model) end)
    press(pid, "1")
    press(pid, "e")

    eventually(fn -> screen_text(pid, screen) =~ "Its answer is written to data/orders.csv" end)
    text = screen_text(pid, screen)
    assert text =~ "Saved to data/orders.csv (88.1 KiB)"
    assert text =~ "APPROVAL: mcp.sales.orders (y allow / n deny / a allow for session)"
    refute text =~ "w always allow"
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
