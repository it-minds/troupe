defmodule Troupe.Agent.EffortTest do
  @moduledoc """
  A session's reasoning effort and temperature: set as an event, folded like the goal,
  sent from the next turn and held to the ceiling, said once when it is.

  The model is the scripted fake, so what a call asked for is read off the requests.
  """

  use Troupe.SessionCase, async: true

  alias Troupe.Agent.Server
  alias Troupe.Log.Fold

  @model "claude-opus-4-6"

  defp start(context, opts) do
    {overrides, opts} = Keyword.pop(opts, :config_overrides, [])
    start_session(context, [config_overrides: [model: @model] ++ overrides] ++ opts)
  end

  defp say(sid, text) do
    Troupe.send_input(sid, text)
    await_state(sid, [:idle], 10_000)
  end

  defp sent(fake), do: Enum.map(Fake.requests(fake), & &1.reasoning_effort)

  defp choose(sid, change) do
    :ok = Troupe.set_effort(sid, change, Event.Actor.user("idp|ada", "Ada"))
  end

  defp await_change(sid), do: await_event(sid, :session_effort_changed)

  test "the choice goes with the next turn's calls and none of the running turn's", context do
    %{session: session, fake: fake} =
      start(context,
        delay_ms: 300,
        steps: [{:tools, [{"todo_read", %{}}]}, {:text, "one"}, {:text, "two"}]
      )

    sid = session.id
    Troupe.subscribe(sid)
    Troupe.send_input(sid, "go")
    await_event(sid, :llm_request)
    choose(sid, %{effort: "low"})
    await_state(sid, [:idle], 10_000)
    changed = await_change(sid)
    assert changed.data == %{"effort" => "low"}
    assert changed.actor.subject == "idp|ada"
    say(sid, "again")

    assert sent(fake) == [nil, nil, "low"]
    assert Fold.state(Troupe.events(sid))["agents"]["root"]["effort"] == "low"
  end

  test "default drops it, and setting the same value writes nothing", context do
    %{session: session, fake: fake} = start(context, steps: [{:text, "a"}, {:text, "b"}])
    sid = session.id
    Troupe.subscribe(sid)

    choose(sid, %{effort: "high", temperature: nil})
    await_change(sid)
    choose(sid, %{effort: "high"})
    say(sid, "one")
    choose(sid, %{effort: nil})
    await_change(sid)
    say(sid, "two")

    assert sent(fake) == ["high", nil]

    assert [%{data: %{"effort" => "high"}}, %{data: data}] =
             events_of_type(sid, :session_effort_changed)

    assert data == %{}
    refute Map.has_key?(Fold.state(Troupe.events(sid))["agents"]["root"], "effort")
  end

  test "a restarted root keeps it", context do
    %{session: session, fake: fake} = start(context, steps: [{:text, "a"}, {:text, "b"}])
    sid = session.id
    Troupe.subscribe(sid)
    choose(sid, %{effort: "high"})
    await_change(sid)
    say(sid, "one")

    root = Registry.agent_pid(sid, ["root"])
    ref = Process.monitor(root)
    Process.exit(root, :kill)
    assert_receive {:DOWN, ^ref, :process, ^root, :killed}
    await_event(sid, :agent_restarted)

    Troupe.send_input(sid, "two")
    eventually(fn -> length(Fake.requests(fake)) == 2 end)
    assert sent(fake) == ["high", "high"]
    assert Troupe.effort(sid)["effort"]["chosen"] == "high"
  end

  test "a dormant session answers the choice from the log and starts no tree", context do
    %{session: session} = start(context, steps: [])
    sid = session.id
    Troupe.subscribe(sid)
    choose(sid, %{effort: "medium", temperature: nil})
    await_change(sid)
    :ok = Troupe.stop_session(sid)
    eventually(fn -> Registry.whereis({:session, sid}) == nil end)

    assert %{"model" => nil, "effort" => %{"chosen" => "medium", "takes" => nil}} =
             Troupe.effort(sid)

    assert Registry.whereis({:session, sid}) == nil
    assert {:error, :no_session} = Troupe.set_effort(sid, %{effort: "low"})
  end

  test "a subagent on the same model has it, one on another has not", context do
    write_file(context, ".troupe/agents/other.md", """
    ---
    description: a subagent on the cheap model
    mode: subagent
    model: cheap
    ---
    Look.
    """)

    %{session: session, fake: fake} =
      start(context,
        config_overrides: [small_model: "claude-haiku-4-5"],
        routes: %{
          "root" => [
            {:tools,
             [{"delegate", brief("explore", "look")}, {"delegate", brief("other", "look")}]},
            {:text, "done"}
          ]
        }
      )

    sid = session.id
    Troupe.subscribe(sid)
    choose(sid, %{effort: "high"})
    await_change(sid)
    say(sid, "delegate")

    by_model = Fake.requests(fake) |> Enum.group_by(& &1.model, & &1.reasoning_effort)
    assert Enum.all?(by_model[@model], &(&1 == "high"))
    assert [nil | _] = by_model["claude-haiku-4-5"]
  end

  test "the summariser is held to the ceiling and has no choice", context do
    %{session: session, fake: fake} =
      start(context,
        config_overrides: [
          context_window: 120,
          compact_at: 0.5,
          model: "claude-opus-5-6",
          max_effort: "low"
        ],
        steps: [
          {:tools, [{"todo_read", %{}}]},
          {:tools, [{"todo_read", %{}}]},
          {:tools, [{"todo_read", %{}}]},
          {:text, "a summary of everything that happened earlier"},
          {:text, "carrying on"}
        ]
      )

    sid = session.id
    Troupe.subscribe(sid)
    say(sid, "do several things")

    summariser = Enum.find(Fake.requests(fake), &(&1.system =~ "compress a coding session"))
    assert summariser.reasoning_effort == "low"
    assert summariser.temperature == nil
  end

  test "an effort above the ceiling is sent lowered and said once, also after a restart",
       context do
    %{session: session, fake: fake} =
      start(context,
        config_overrides: [model: "claude-opus-5-6", max_effort: "medium"],
        steps: [{:text, "a"}, {:text, "b"}]
      )

    sid = session.id
    Troupe.subscribe(sid)

    assert {:error, {:refused, "This session allows reasoning effort up to medium."}} =
             Troupe.set_effort(sid, %{effort: "high"})

    # Chosen under a looser limit, as a ceiling lowered since would leave it.
    root = Registry.agent_pid(sid, ["root"])
    :ok = Server.set_effort(root, %{effort: "high"})
    await_change(sid)
    say(sid, "one")

    ref = Process.monitor(root)
    Process.exit(root, :kill)
    assert_receive {:DOWN, ^ref, :process, ^root, :killed}
    await_event(sid, :agent_restarted)
    Troupe.send_input(sid, "two")
    eventually(fn -> length(Fake.requests(fake)) == 2 end)

    assert sent(fake) == ["medium", "medium"]

    assert [note] = events_of_type(sid, "config_note")
    assert note.data["key"] == "max_effort"
    assert note.data["effort"] == "high"

    assert note.data["message"] ==
             "This session allows reasoning effort up to medium, so high is sent as medium."
  end

  test "a second agent's lowered call is not said again", context do
    %{session: session} =
      start(context,
        config_overrides: [
          model: "claude-opus-5-6",
          max_effort: "low",
          small_model: "claude-opus-5-6"
        ],
        routes: %{
          "root" => [{:tools, [{"delegate", brief("explore", "look")}]}, {:text, "done"}]
        }
      )

    sid = session.id
    Troupe.subscribe(sid)
    root = Registry.agent_pid(sid, ["root"])
    :ok = Server.set_effort(root, %{effort: "max"})
    await_change(sid)
    say(sid, "delegate")

    assert [_once] = events_of_type(sid, "config_note")
  end

  test "temperature goes with a model that takes one, and every refusal is a sentence", context do
    %{session: session, fake: fake} = start(context, steps: [{:text, "a"}])
    sid = session.id
    Troupe.subscribe(sid)
    choose(sid, %{temperature: 0.2})
    await_change(sid)
    say(sid, "one")
    assert [%{temperature: 0.2, reasoning_effort: nil}] = Fake.requests(fake)

    assert {:error, {:refused, "The reasoning effort is one of " <> _}} =
             Troupe.set_effort(sid, %{effort: "turbo"})

    assert {:error, {:refused, "The temperature is a number from 0 to 1."}} =
             Troupe.set_effort(sid, %{temperature: 2})

    assert {:error,
            {:refused,
             "claude-opus-4-6 takes no temperature beside a reasoning effort, which is high here."}} =
             Troupe.set_effort(sid, %{effort: "high", temperature: 0.5})

    :ok = Troupe.set_effort(sid, %{effort: nil, temperature: nil})
  end

  test "a model that always reasons refuses none and takes no temperature", context do
    %{session: session} = start(context, config_overrides: [model: "claude-opus-5-6"], steps: [])
    sid = session.id

    assert {:error, {:refused, "claude-opus-5-6 always reasons; low is the least it takes."}} =
             Troupe.set_effort(sid, %{effort: "none"})

    assert {:error, {:refused, "claude-opus-5-6 takes no temperature."}} =
             Troupe.set_effort(sid, %{temperature: 0.2})

    view = Troupe.effort(sid)
    assert view["model"] == "claude-opus-5-6"
    assert view["effort"]["choices"] == ~w(low medium high xhigh max)
    assert view["temperature"]["why"] == "claude-opus-5-6 takes no temperature."
  end
end
