defmodule Troupe.Agent.TurnActorTest do
  @moduledoc """
  Who a turn is for, as a tool's ctx carries it (`turn_actor`): the person whose input
  started the turn, a subagent's the turn's that delegated to it, the same after the agent
  is restarted, and nobody for an input no person typed. What an MCP server told who a turn
  is for is told (`Troupe.MCP.acting_for/3`).
  """

  use Troupe.SessionCase, async: true

  alias Troupe.Session.ClientTools

  @ada Event.Actor.user("idp|ada", "Ada")
  @grace Event.Actor.user("idp|grace", "Grace")

  test "is the person whose input started the turn, turn by turn", context do
    %{session: session} =
      start(context,
        steps: [
          {:tools, [{"client.notes.who", %{}}]},
          {:text, "Asked."},
          {:tools, [{"client.notes.who", %{}}]},
          {:text, "Asked again."},
          {:tools, [{"client.notes.who", %{}}]},
          {:text, "And once more."}
        ]
      )

    sid = session.id
    offer_who(sid)

    turn(sid, "who is this for?", @ada)
    assert_receive {:turn_actor, "idp|ada"}

    turn(sid, "and now?", @grace)
    assert_receive {:turn_actor, "idp|grace"}

    # An input with no person behind it, as a trigger's prompt is, is nobody's.
    turn(sid, "and without anybody?", nil)
    assert_receive {:turn_actor, nil}
  end

  test "a subagent's calls are for the turn that delegated to it", context do
    %{session: session} =
      start(context,
        routes: %{
          "root" => [
            {:tools, [{"delegate", brief("general", "ask who")}]},
            {:text, "Delegated."}
          ],
          "general" => [
            {:tools, [{"client.notes.who", %{}}]},
            {:text_and_tools, "Asked.", [{"finish", finished("asked")}]}
          ]
        }
      )

    sid = session.id
    offer_who(sid)
    turn(sid, "ask through a helper", @ada)
    assert_receive {:turn_actor, "idp|ada"}
  end

  test "a root restarted in the middle of a turn names the same person", context do
    %{session: session} =
      start(context,
        steps: [{:tools, [{"client.notes.wait", %{}}]}, {:text, "Done."}]
      )

    sid = session.id
    offer_wait(sid)
    Troupe.send_input(sid, "wait a moment", :user, @ada)

    assert_receive {:mid_turn, "idp|ada", waiting}, 10_000
    agent = Registry.agent_pid(sid, ["root"])
    ref = Process.monitor(agent)
    Process.exit(agent, :kill)
    assert_receive {:DOWN, ^ref, :process, ^agent, :killed}, 2_000
    send(waiting, :go)

    # Restarted, it runs the call again: for whom the log says the turn was.
    assert_receive {:mid_turn, "idp|ada", again}, 10_000
    send(again, :go)
    await_event(sid, :turn_ended, 10_000)
  end

  defp start(context, opts) do
    %{session: session} = started = start_session(context, opts)
    Troupe.subscribe(session.id)
    started
  end

  defp turn(sid, text, actor) do
    Troupe.send_input(sid, text, :user, actor)
    await_event(sid, :turn_ended, 10_000)
  end

  defp offer_who(sid) do
    test = self()

    offer(sid, "notes.who", fn _args, ctx ->
      send(test, {:turn_actor, ctx.turn_actor})
      {:ok, "asked"}
    end)
  end

  defp offer_wait(sid) do
    test = self()

    offer(sid, "notes.wait", fn _args, ctx ->
      send(test, {:mid_turn, ctx.turn_actor, self()})

      receive do
        :go -> {:ok, "waited"}
      after
        30_000 -> {:error, "nobody said go"}
      end
    end)
  end

  defp offer(sid, name, run) do
    {:ok, challenge} = ClientTools.challenge(sid, self(), "ada", [name])
    consent = %{"challenge" => challenge["challenge"], "confirmed_by" => "ada"}

    spec = %{
      name: name,
      description: "A tool of #{name}.",
      schema: %{"type" => "object"},
      run: run
    }

    assert {:ok, [_]} =
             ClientTools.register(sid, self(), consent, specs: [spec], subject: "ada")
  end
end
