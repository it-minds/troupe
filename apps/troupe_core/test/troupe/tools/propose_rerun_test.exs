defmodule Troupe.Tools.ProposeRerunTest do
  @moduledoc """
  The person's request to put a report on a schedule, raised by the agent (#1355): the same
  `proposal_made` the rule writes, with the rule's draft, checked by the host as the rule's
  is; offered only where proposals are made and in a session a person started; not held to
  the rule's once; and refused, saying why in the host's words, where nothing could be
  turned on. `async: false`, as it installs the host's functions in the application
  environment.
  """

  use Troupe.SessionCase, async: false

  alias Troupe.Session.Proposals
  alias Troupe.Session.Proposals.TriggerRule
  alias Troupe.Tools.ProposeRerun

  setup do
    on_exit(fn ->
      Troupe.Proposals.uninstall()
      Troupe.Artifacts.uninstall()
    end)

    test = self()

    Troupe.Artifacts.install(fn params, _ctx ->
      {:ok,
       %{
         "id" => params["id"] || "art-weekly",
         "version" => if(params["id"], do: 2, else: 1),
         "title" => params["title"],
         "url" => "https://artifacts.example.test/a/art-weekly/"
       }}
    end)

    install = fn answer ->
      Troupe.Proposals.install(
        fn session_id, proposal ->
          send(test, {:checked, session_id, proposal})
          answer
        end,
        fn _session_id, _kind, _key -> :ok end,
        record: fn session_id, data ->
          send(test, {:recorded, session_id, data})
          :ok
        end
      )
    end

    %{install: install}
  end

  @publish {"publish_artifact",
            %{
              "title" => "Weekly numbers",
              "kind" => "html",
              "files" => ["index.html"],
              "teams" => ["reports"]
            }}

  @ask {"propose_rerun", %{"artifact" => "art-weekly", "schedule" => "every Monday"}}

  defp reporting(context, steps, opts \\ []) do
    File.write!(Path.join(context.workspace, "index.html"), "<h1>Numbers</h1>")
    %{session: session} = start_session(context, [steps: steps] ++ opts)
    :ok = Troupe.subscribe(session.id)
    session
  end

  defp turn(session, text) do
    Troupe.send_input(session.id, text)
    await_event(session.id, "turn_ended", 10_000)
  end

  defp completed(session, name) do
    session.id
    |> events_of_type("tool_call_completed")
    |> Enum.filter(&(&1.data["name"] == name))
  end

  test "the agent's call makes the rule's proposal, checked by the host, and a card appears",
       %{install: install} = context do
    install.({:ok, %{"propose" => true, "mode" => "direct"}})

    session =
      reporting(context, [
        {:tools, [{"shell", %{"command" => "curl --version"}}]},
        {:tools, [@publish]},
        {:tools, [@ask]},
        {:text, "There is a card to turn it on."}
      ])

    turn(session, "Pull the numbers every Monday, publish the report, and put it on a schedule")

    assert [made] = events_of_type(session.id, "proposal_made")
    assert_received {:checked, _, %{"kind" => "trigger", "key" => "artifact:art-weekly"}}

    # What the rule would have drafted from the same log, word for word.
    rule =
      session.id
      |> Troupe.events()
      |> Enum.filter(&(&1.seq < made.seq))
      |> Enum.reduce(TriggerRule.new(), &TriggerRule.fold(&2, &1))

    assert made.data["draft"] == TriggerRule.draft(rule)["draft"]
    assert made.data["title"] == "Rerun this report every Monday?"
    assert made.data["why"] =~ "Asked for in this session. It was built from live data"
    assert made.data["mode"] == "direct"
    assert made.data["options"] == ["accepted", "later", "never"]

    assert [%{data: %{"ok" => true, "content" => "Proposed: a card" <> _}}] =
             completed(session, "propose_rerun")

    assert_receive {:recorded, sid,
                    %{"event" => "made", "by" => "request", "id" => "proposal-1"}},
                   1_000

    assert sid == session.id

    # The rule, at the rest after it, adds no second card: one is open.
    assert [_one] = events_of_type(session.id, "proposal_made")
  end

  test "asked again after not now, it proposes again", %{install: install} = context do
    install.({:ok, %{"propose" => true, "mode" => "direct"}})

    session =
      reporting(context, [
        {:tools, [@publish]},
        {:tools, [@ask]},
        {:text, "Proposed."},
        {:tools, [@ask]},
        {:text, "Proposed again."}
      ])

    turn(session, "Publish the numbers and rerun them every Monday")
    assert [%{data: %{"id" => "proposal-1"}}] = events_of_type(session.id, "proposal_made")
    assert :ok = Proposals.answer(session.id, "proposal-1", "later")

    assert_receive {:recorded, _,
                    %{"event" => "answered", "decision" => "later", "id" => "proposal-1"}},
                   1_000

    turn(session, "Actually, do put it on a schedule every Monday")

    assert [_, %{data: %{"id" => "proposal-2", "key" => "artifact:art-weekly"}}] =
             events_of_type(session.id, "proposal_made")
  end

  test "where nothing could be turned on, the answer says why and no card is made",
       %{install: install} = context do
    for {answer, said} <- [
          {{:ok, %{"propose" => false, "reason" => "reports does not let members schedule"}},
           "nothing proposed: reports does not let members schedule"},
          {{:ok, %{"propose" => true, "mode" => "gitops"}},
           "nothing proposed: this plane's triggers are kept in a repository"},
          {{:ok,
            %{
              "propose" => true,
              "mode" => "unavailable",
              "reason" => "the profile reports asks before publish_artifact"
            }}, "nothing proposed: the profile reports asks before publish_artifact"}
        ] do
      install.(answer)

      session =
        reporting(context, [{:tools, [@publish]}, {:tools, [@ask]}, {:text, "Told them."}])

      turn(session, "Publish the numbers and rerun them every Monday")

      assert [%{data: %{"ok" => false, "content" => content}}] =
               completed(session, "propose_rerun")

      assert content =~ said
      assert events_of_type(session.id, "proposal_made") == []
    end
  end

  test "an artifact the session did not publish, or a schedule it cannot read, is refused",
       %{install: install} = context do
    install.({:ok, %{"propose" => true, "mode" => "direct"}})

    session =
      reporting(context, [
        {:tools, [@publish]},
        {:tools, [{"propose_rerun", %{"artifact" => "art-other", "schedule" => "every Monday"}}]},
        {:tools,
         [{"propose_rerun", %{"artifact" => "art-weekly", "schedule" => "now and then"}}]},
        {:text, "Neither."}
      ])

    turn(session, "Publish the numbers and rerun them")

    assert [other, unread] = completed(session, "propose_rerun")
    assert other.data["content"] =~ ~s("art-other" is not one: it published `art-weekly`)
    assert unread.data["content"] =~ ~s(the schedule "now and then" is not one this reads)
    assert events_of_type(session.id, "proposal_made") == []
  end

  test "offered only where proposals are made, in a session a person started",
       %{install: install} = context do
    session = reporting(context, [])
    refute ProposeRerun.available?(session.id)
    refute Enum.any?(Troupe.Tools.all(session.id), &(&1 == ProposeRerun))

    install.({:ok, %{"propose" => true, "mode" => "direct"}})
    assert ProposeRerun.available?(session.id)
    assert ProposeRerun in Troupe.Tools.all(session.id)

    run = reporting(context, [], origin: %{"kind" => "trigger", "trigger" => "reports/weekly"})
    refute ProposeRerun.available?(run.id)
    refute ProposeRerun in Troupe.Tools.all(run.id)

    Troupe.Proposals.uninstall()
    refute ProposeRerun in Troupe.Tools.all(session.id)
  end
end
