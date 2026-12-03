defmodule Troupe.Worker.ActingForTest do
  @moduledoc """
  The pod's assertions of whom a turn is for: asked of the plane once per session, server
  and person, reused within their life, asked again for one a server refused, the plane's
  word that nobody is named kept a while, and a failure said without the call being made.
  """

  use ExUnit.Case, async: true

  alias Troupe.MCP.Server
  alias Troupe.Worker.ActingFor

  @server %Server{name: "chat", url: "https://chat.example.net/mcp", acting_for: true}
  @turn %{session_id: "s-1", actor: "idp|ada"}

  setup context do
    test = self()
    {:ok, answers} = Agent.start_link(fn -> [] end)

    request = fn method, params ->
      send(test, {:asked, method, params})

      Agent.get_and_update(answers, fn
        [answer | rest] -> {answer, rest}
        [] -> {{:error, %{"message" => "unavailable"}}, []}
      end)
    end

    name = :"acting_for_#{context.test}"
    start_supervised!({ActingFor, name: name, install: false, request: request})
    %{process: name, answers: answers}
  end

  defp answers(%{answers: answers}, list), do: Agent.update(answers, fn _ -> list end)

  defp later(seconds), do: System.system_time(:second) + seconds

  test "asks the plane once and hands the same one out within its life", context do
    answers(context, [{:ok, %{"assertion" => "jwt-1", "expires_at" => later(600)}}])

    assert {:ok, "jwt-1"} = ActingFor.assertion(context.process, @server, @turn, nil)

    assert_received {:asked, "mcp.acting_for",
                     %{"session_id" => "s-1", "server" => "chat", "actor" => "idp|ada"}}

    assert {:ok, "jwt-1"} = ActingFor.assertion(context.process, @server, @turn, nil)
    refute_received {:asked, _, _}
  end

  test "another person's turn is asked for on its own", context do
    answers(context, [
      {:ok, %{"assertion" => "jwt-ada", "expires_at" => later(600)}},
      {:ok, %{"assertion" => "jwt-bo", "expires_at" => later(600)}}
    ])

    assert {:ok, "jwt-ada"} = ActingFor.assertion(context.process, @server, @turn, nil)

    assert {:ok, "jwt-bo"} =
             ActingFor.assertion(context.process, @server, %{@turn | actor: "idp|bo"}, nil)
  end

  test "one within a minute of expiring is not handed out", context do
    answers(context, [
      {:ok, %{"assertion" => "jwt-old", "expires_at" => later(30)}},
      {:ok, %{"assertion" => "jwt-new", "expires_at" => later(600)}}
    ])

    assert {:ok, "jwt-old"} = ActingFor.assertion(context.process, @server, @turn, nil)
    assert {:ok, "jwt-new"} = ActingFor.assertion(context.process, @server, @turn, nil)
  end

  test "one the server refused is replaced, not handed out again", context do
    answers(context, [
      {:ok, %{"assertion" => "jwt-1", "expires_at" => later(600)}},
      {:ok, %{"assertion" => "jwt-2", "expires_at" => later(600)}}
    ])

    assert {:ok, "jwt-1"} = ActingFor.assertion(context.process, @server, @turn, nil)
    assert {:ok, "jwt-2"} = ActingFor.assertion(context.process, @server, @turn, "jwt-1")
    assert {:ok, "jwt-2"} = ActingFor.assertion(context.process, @server, @turn, nil)
  end

  test "the plane's word that nobody is named is kept", context do
    answers(context, [{:ok, %{"none" => "nobody is named for this turn"}}])

    assert :none = ActingFor.assertion(context.process, @server, @turn, nil)
    assert_received {:asked, _, _}
    assert :none = ActingFor.assertion(context.process, @server, @turn, nil)
    refute_received {:asked, _, _}
  end

  test "a refusal is a sentence with the plane's reason, and is not kept", context do
    answers(context, [
      {:error, %{"message" => "forbidden", "data" => %{"reason" => "the person is deactivated"}}},
      {:ok, %{"assertion" => "jwt-1", "expires_at" => later(600)}}
    ])

    assert {:error, sentence} = ActingFor.assertion(context.process, @server, @turn, nil)
    assert sentence =~ "mcp server chat"
    assert sentence =~ "the person is deactivated"
    assert sentence =~ "the call was not made without it"

    assert {:ok, "jwt-1"} = ActingFor.assertion(context.process, @server, @turn, nil)
  end

  test "with nothing running to ask, the call is refused with a sentence" do
    assert {:error, sentence} = ActingFor.assertion(:nobody_here, @server, @turn, nil)
    assert sentence =~ "nothing on this pod asks who a turn is for"
  end
end
