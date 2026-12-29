defmodule Troupe.Session.Proposals.TriggerRuleTest do
  @moduledoc """
  When the harness offers a trigger that reruns a report (#1208): a publish in the turn
  that just ended, after a read of live data earlier in the session, in a session a person
  started; the schedule from the person's own words; the prompt that publishes the next
  version of the same artifact; and the run's terms that let it do so unasked.
  """

  use ExUnit.Case, async: true

  alias Troupe.Config.Permissions
  alias Troupe.Protocol.Event
  alias Troupe.Session.Proposals.TriggerRule

  defp ev(type, data, agent \\ ["root"]),
    do: %Event{
      type: type,
      agent: agent,
      data: data,
      seq: System.unique_integer([:positive, :monotonic])
    }

  defp created(extra \\ %{}),
    do:
      ev(
        "session_created",
        Map.merge(
          %{
            "kind" => "team",
            "profile" => "reports",
            "visibility" => "team",
            "owner" => "ada@example.test"
          },
          extra
        )
      )

  defp call(id, name, args, completed \\ %{}) do
    [
      ev("tool_call_started", %{"call_id" => id, "name" => name, "args" => args}),
      ev(
        "tool_call_completed",
        Map.merge(%{"call_id" => id, "name" => name, "ok" => true, "content" => "ok"}, completed)
      )
    ]
  end

  defp publish(
         id \\ "p-1",
         args \\ %{
           "title" => "Weekly numbers",
           "kind" => "html",
           "files" => ["index.html"],
           "teams" => ["reports"]
         }
       ) do
    call(id, "publish_artifact", args, %{
      "artifact" => %{
        "id" => "art-weekly",
        "version" => 1,
        "url" => "https://a.example.test/a/art-weekly/"
      }
    })
  end

  defp fold(events),
    do: Enum.reduce(List.flatten(events), TriggerRule.new(), &TriggerRule.fold(&2, &1))

  defp said(text), do: ev("user_input", %{"source" => "user", "text" => text})

  test "a publish after a live read in a person's session drafts a weekly rerun of it" do
    rule =
      fold([
        created(),
        ev("agent_started", %{"profile" => "analyst", "mode" => "primary"}),
        said("Pull this week's numbers and make the report"),
        call("c-1", "web_fetch", %{"url" => "https://stats.example.test/week"}),
        call("c-2", "shell", %{"command" => "psql -c 'select 1' | head -5"}),
        call("c-3", "mcp.crm.list_deals", %{}),
        publish()
      ])

    assert %{"kind" => "trigger", "key" => "artifact:art-weekly", "draft" => draft} =
             proposal = TriggerRule.draft(rule)

    assert proposal["title"] == "Rerun this report every week?"
    assert proposal["why"] =~ "1 page fetched, 1 MCP tool and 1 query from the shell"

    assert draft["source"] == %{"kind" => "schedule", "cron" => "0 6 * * 1", "tz" => "UTC"}
    assert draft["profile"] == "reports"
    assert draft["agent"] == "analyst"
    assert draft["visibility"] == "team"
    assert draft["review"] == "required"
    assert draft["notify"] == ["ada@example.test"]
    assert draft["name"] == "rerun-weekly-numbers"
    assert draft["artifact"]["id"] == "art-weekly"

    assert draft["terms"] == %{
             "budget_micros" => 1_000_000,
             "approvals" => "deny",
             "allow" => [
               "publish_artifact",
               "web_fetch",
               "shell(psql)",
               "shell(head)",
               "mcp(crm.list_deals)"
             ]
           }

    prompt = draft["prompt_template"]
    assert String.starts_with?(prompt, "Pull this week's numbers and make the report")
    assert prompt =~
             "These steps made the last one, in order:\n\n1. Fetch https://stats.example.test/week\n" <>
               "2. Run `psql -c 'select 1' | head -5`\n3. Call the MCP tool crm.list_deals"

    assert prompt =~ "Where a step names a date or a period, use the one this run is for."
    refute prompt =~ "(script)"
    assert draft["commands"] == ["psql -c 'select 1'", "head -5"]
    assert draft["left_out"] == 0
    assert prompt =~ "`id` `art-weekly`, which keeps who reads it"
    refute prompt =~ "visibility"
    # Nothing a trigger's template would read as a placeholder.
    refute prompt =~ "{{"
  end

  test "no live read, nothing published, or an unlisted command: no draft" do
    assert TriggerRule.draft(
             fold([
               created(),
               said("write it up"),
               call("c-1", "read_file", %{"path" => "a"}),
               publish()
             ])
           ) == nil

    assert TriggerRule.draft(
             fold([
               created(),
               said("look"),
               call("c-1", "web_fetch", %{"url" => "https://x.test"})
             ])
           ) == nil

    assert TriggerRule.draft(
             fold([created(), call("c-1", "shell", %{"command" => "ls -la"}), publish()])
           ) == nil

    # A failed read read nothing.
    failed = [
      ev("tool_call_started", %{
        "call_id" => "c-1",
        "name" => "web_fetch",
        "args" => %{"url" => "https://x.test"}
      }),
      ev("tool_call_completed", %{
        "call_id" => "c-1",
        "name" => "web_fetch",
        "ok" => false,
        "content" => "no"
      })
    ]

    assert TriggerRule.draft(fold([created(), failed, publish()])) == nil
  end

  test "the publish must be this turn's: the read may be any earlier turn's" do
    read_then_rest =
      fold([created(), call("c-1", "web_fetch", %{"url" => "https://x.test"})])
      |> TriggerRule.rested()

    assert TriggerRule.draft(
             Enum.reduce(
               List.flatten([said("now publish"), publish()]),
               read_then_rest,
               &TriggerRule.fold(&2, &1)
             )
           )

    published_then_rest =
      fold([created(), call("c-1", "web_fetch", %{"url" => "https://x.test"}), publish()])
      |> TriggerRule.rested()

    assert TriggerRule.draft(published_then_rest) == nil
  end

  test "never in a session a trigger, an agent or another agent's call started" do
    read_and_publish = [call("c-1", "web_fetch", %{"url" => "https://x.test"}), publish()]

    assert TriggerRule.draft(
             fold([
               created(%{"origin" => %{"kind" => "trigger", "trigger" => "nightly"}}),
               read_and_publish
             ])
           ) == nil

    assert TriggerRule.draft(fold([created(%{"origin" => %{"kind" => "a2a"}}), read_and_publish])) ==
             nil

    assert TriggerRule.draft(
             fold([created(%{"origin" => %{"kind" => "agent"}}), read_and_publish])
           ) == nil

    assert TriggerRule.draft(
             fold([created(), ev("trigger_fired", %{"source" => "schedule"}), read_and_publish])
           ) == nil

    assert TriggerRule.draft(
             fold([
               created(%{"origin" => %{"kind" => "user", "device" => "laptop"}}),
               read_and_publish
             ])
           )
  end

  test "the audience chosen at the approval is the one the rerun publishes to" do
    args = %{"title" => "Deals", "kind" => "markdown", "files" => ["deals.md"]}

    rule =
      fold([
        created(),
        call("c-1", "web_fetch", %{"url" => "https://x.test"}),
        ev("tool_call_started", %{
          "call_id" => "p-1",
          "name" => "publish_artifact",
          "args" => args
        }),
        ev("approval_decided", %{
          "call_id" => "p-1",
          "tool" => "publish_artifact",
          "args" => args,
          "agent_path" => ["root"],
          "decision" => "allow",
          "visibility" => "private"
        }),
        ev("tool_call_completed", %{
          "call_id" => "p-1",
          "name" => "publish_artifact",
          "ok" => true,
          "content" => "ok",
          "artifact" => %{"id" => "art-deals", "version" => 1}
        })
      ])

    draft = TriggerRule.draft(rule)["draft"]
    assert draft["artifact"]["visibility"] == "private"
    assert draft["prompt_template"] =~ "`id` `art-deals`, which keeps who reads it"
  end

  test "the schedule is the person's own words, else Monday at six UTC" do
    assert TriggerRule.schedule("Do this every Monday please") == {"0 6 * * 1", "every Monday"}
    assert TriggerRule.schedule("each friday, the numbers") == {"0 6 * * 5", "every Friday"}
    assert TriggerRule.schedule("I need it daily") == {"0 6 * * *", "every day"}
    assert TriggerRule.schedule("refresh it every morning") == {"0 6 * * *", "every day"}
    assert TriggerRule.schedule("on weekdays") == {"0 6 * * 1-5", "every weekday"}
    assert TriggerRule.schedule("a monthly summary") == {"0 6 1 * *", "every month"}
    assert TriggerRule.schedule("weekly is fine") == {"0 6 * * 1", "every week"}
    assert TriggerRule.schedule("make me a report") == {"0 6 * * 1", "every week"}

    rule =
      fold([
        created(),
        said("Every day, fetch the prices"),
        call("c-1", "web_fetch", %{"url" => "https://x.test"}),
        publish()
      ])

    assert %{
             "title" => "Rerun this report every day?",
             "draft" => %{"source" => %{"cron" => "0 6 * * *"}}
           } = TriggerRule.draft(rule)
  end

  test "a schedule the person named to the agent is read, or refused rather than guessed" do
    assert TriggerRule.read_schedule("every Monday") == {:ok, {"0 6 * * 1", "every Monday"}}
    assert TriggerRule.read_schedule("weekly") == {:ok, {"0 6 * * 1", "every week"}}
    assert TriggerRule.read_schedule("monthly") == {:ok, {"0 6 1 * *", "every month"}}

    assert TriggerRule.read_schedule(" 30  7 * * 1-5 ") ==
             {:ok, {"30 7 * * 1-5", "on the schedule 30 7 * * 1-5 (UTC)"}}

    assert {:error, "the schedule \"now and then\" is not one this reads" <> _} =
             TriggerRule.read_schedule("now and then")

    assert {:error, _} = TriggerRule.read_schedule(nil)
  end

  test "what the person asks for: any artifact the session published, their schedule and words" do
    rule =
      fold([
        created(),
        said("Pull the numbers and make the report"),
        call("c-1", "web_fetch", %{"url" => "https://stats.example.test/week"}),
        publish(),
        ev("turn_ended", %{"reason" => "done"}),
        said("Put that on a schedule, every weekday")
      ])
      |> TriggerRule.rested()

    # The rule has nothing to say at this rest, nothing published in it; the request does.
    assert TriggerRule.draft(rule) == nil

    assert {:ok, asked} = TriggerRule.requested(rule, "art-weekly", "every weekday", nil)
    assert asked["key"] == "artifact:art-weekly"
    assert asked["title"] == "Rerun this report every weekday?"

    assert asked["why"] =~
             ~r/^Asked for in this session\. It was built from live data \(1 page fetched\)/

    assert asked["draft"]["source"]["cron"] == "0 6 * * 1-5"
    assert asked["draft"]["prompt_template"] =~ ~r/^Pull the numbers and make the report\n\n/
    assert asked["draft"]["terms"]["allow"] == ["publish_artifact", "web_fetch"]

    assert {:ok, own} =
             TriggerRule.requested(rule, "art-weekly", "daily", "Only the totals, please")

    assert own["draft"]["prompt_template"] =~ ~r/^Only the totals, please\n\n/

    assert {:error, "only an artifact this session published" <> _} =
             TriggerRule.requested(rule, "art-other", "daily", nil)

    # A report built from no live read is the person's to schedule too, since they asked.
    plain = fold([created(), said("Make the report"), publish()])

    assert {:ok, %{"why" => "Asked for in this session."}} =
             TriggerRule.requested(plain, "art-weekly", "daily", nil)

    triggered = fold([created(), ev("trigger_fired", %{}), said("Make it"), publish()])

    assert {:error, "a session something other than a person started" <> _} =
             TriggerRule.requested(triggered, "art-weekly", "daily", nil)
  end

  defp shell(id, command, completed \\ %{}), do: call(id, "shell", %{"command" => command}, completed)

  defp fetch(id, url), do: call(id, "web_fetch", %{"url" => url})

  defp drafted(events), do: TriggerRule.draft(fold([created(), events]))["draft"]

  defp turns(turns) do
    Enum.reduce(turns, TriggerRule.new(), fn events, rule ->
      rested =
        if rule == TriggerRule.new(), do: rule, else: TriggerRule.rested(rule)

      Enum.reduce(List.flatten(events), rested, &TriggerRule.fold(&2, &1))
    end)
  end

  test "the steps are the publishing turn's, not the session's first reads" do
    early = for n <- 1..10, do: fetch("e-#{n}", "https://early.example.test/#{n}")

    draft =
      TriggerRule.draft(
        turns([
          [created(), said("Look around"), early],
          [
            said("Make the report from the CRM"),
            call("c-1", "mcp.crm.list_deals", %{"stage" => "won"}),
            shell("c-2", "node build.mjs"),
            publish()
          ]
        ])
      )["draft"]

    prompt = draft["prompt_template"]
    assert prompt =~ ~s(1. Call the MCP tool crm.list_deals with {"stage":"won"})
    assert prompt =~ "2. Run `node build.mjs`"
    refute prompt =~ "early.example.test"
    assert String.starts_with?(prompt, "Make the report from the CRM\n\n")
    assert draft["terms"]["allow"] == ["publish_artifact", "mcp(crm.list_deals)", "shell(node)"]
  end

  test "a publish with no read in its turn takes the nearest turn that has one" do
    prompt =
      TriggerRule.draft(
        turns([
          [created(), said("first"), fetch("a", "https://one.test")],
          [said("second"), fetch("b", "https://two.test"), shell("b2", "node one.mjs")],
          [said("third"), shell("c", "node two.mjs")],
          [said("publish it"), publish()]
        ])
      )["draft"]["prompt_template"]

    assert String.starts_with?(prompt, "second\n\nthird\n\npublish it\n\n")
    assert prompt =~ "1. Fetch https://two.test\n2. Run `node one.mjs`\n3. Run `node two.mjs`"
    refute prompt =~ "one.test"
  end

  test "allow covers every program of a line" do
    lines = [
      "psql -c 'select 1' | head -5",
      "cd site && NODE_ENV=production npm run build",
      "kubectl get pods | grep api"
    ]

    draft = drafted([Enum.with_index(lines, &shell("c-#{&2}", &1)), publish()])

    assert draft["terms"]["allow"] == [
             "publish_artifact",
             "shell(psql)",
             "shell(head)",
             "shell(cd)",
             "shell(npm)",
             "shell(kubectl get)",
             "shell(grep)"
           ]

    rules = Permissions.from(%{"allow" => draft["terms"]["allow"]}, :trigger, "t")

    for line <- lines do
      assert {:allow, _} = Permissions.decide(rules, "shell", %{"command" => line}, "/w")
    end
  end

  test "a failed, timed-out or look-only command is no step" do
    draft =
      drafted([
        fetch("r", "https://x.test"),
        shell("a", "node fails.mjs", %{"exit_status" => 1}),
        shell("b", "node slow.mjs", %{"timed_out" => true}),
        shell("c", "ls -la"),
        shell("d", "grep x y | wc -l"),
        shell("e", "cat a > b", %{"exit_status" => 0}),
        publish()
      ])

    prompt = draft["prompt_template"]
    assert prompt =~ "2. Run `cat a > b`"
    refute prompt =~ "fails.mjs"
    refute prompt =~ "slow.mjs"
    refute prompt =~ "ls -la"
    refute prompt =~ "grep x y"
    assert draft["terms"]["allow"] == ["publish_artifact", "web_fetch", "shell(cat)"]
  end

  test "a line no rule covers is marked and may be saved under rerun/" do
    draft =
      drafted([
        fetch("r", "https://x.test"),
        shell("a", "node build.mjs $(date +%F)"),
        shell("b", "cat <<EOF > a.txt\nhi\nEOF"),
        publish()
      ])

    prompt = draft["prompt_template"]
    assert prompt =~ "2. Run `node build.mjs $(date +%F)` (script)"
    assert prompt =~ "3. Run\n```\ncat <<EOF > a.txt\nhi\nEOF\n```\n(script)"
    assert prompt =~ "save it as a file under rerun/ and run that file."

    assert draft["terms"]["allow"] == [
             "publish_artifact",
             "web_fetch",
             "shell(node)",
             "write_file(rerun/**)",
             "shell(cat)"
           ]
  end

  test "at most 20 steps and 16 rules, the nearest to the publish kept" do
    commands = for n <- 1..40, do: shell("c-#{n}", "tool#{rem(n, 30)} run #{n}")
    draft = drafted([fetch("r", "https://x.test"), commands, publish()])

    assert length(draft["terms"]["allow"]) == 16
    assert draft["prompt_template"] =~ "`tool10 run 40`"
    refute draft["prompt_template"] =~ "`tool1 run 1`"
    assert length(Regex.scan(~r/^\d+\. /m, draft["prompt_template"])) == 20
    assert draft["left_out"] == 41 - 20
  end

  test "files written are steps; those on another mount are not" do
    draft =
      drafted([
        fetch("r", "https://x.test"),
        call("a", "write_file", %{"path" => "session:/data/week.json"}),
        call("b", "edit_file", %{"path" => "report/index.html"}),
        call("c", "write_file", %{"path" => "team:x/a.md"}),
        call("d", "write_file", %{"path" => "/etc/a"}),
        call("e", "write_file", %{"path" => "../a"}),
        publish()
      ])

    assert draft["prompt_template"] =~ "2. Write data/week.json\n3. Edit report/index.html"

    assert draft["terms"]["allow"] == [
             "publish_artifact",
             "web_fetch",
             "write_file(data/week.json)",
             "edit_file(report/index.html)"
           ]
  end

  test "a saved answer's step names its file and allows the call and that path" do
    saved = %{"saved" => %{"path" => "data/orders.csv", "bytes" => 9, "hash" => "sha256:0"}}

    draft =
      drafted([
        call("a", "mcp.sales.orders", %{"week" => "last", "save_answer_to" => "data/orders.csv"}, saved),
        publish()
      ])

    assert draft["prompt_template"] =~
             ~s|Call the MCP tool sales.orders with {"week":"last"}, saving its answer to data/orders.csv (save_answer_to)|

    assert draft["terms"]["allow"] == ["publish_artifact", "mcp(sales.orders)", "write_file(data/orders.csv)"]
  end

  test "an answer saved outside the workspace gives the step a call without a save has" do
    saved = %{"saved" => %{"path" => "team:x/orders.csv", "bytes" => 9, "hash" => "sha256:0"}}

    draft =
      drafted([
        call("a", "mcp.sales.orders", %{"week" => "last", "save_answer_to" => "team:x/orders.csv"}, saved),
        publish()
      ])

    assert draft["prompt_template"] =~ ~s|Call the MCP tool sales.orders with {"week":"last"}|
    refute draft["prompt_template"] =~ "saving its answer"
    assert draft["terms"]["allow"] == ["publish_artifact", "mcp(sales.orders)"]
  end

  test "a person's own request with no read takes the publishing turn's steps" do
    rule = fold([created(), said("Make it"), shell("a", "node build.mjs"), publish()])

    assert {:ok, %{"draft" => draft, "why" => "Asked for in this session."}} =
             TriggerRule.requested(rule, "art-weekly", "daily", nil)

    assert draft["prompt_template"] =~ "1. Run `node build.mjs`"
  end
end
