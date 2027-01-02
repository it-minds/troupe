defmodule Troupe.OwnTriggersCommandTest do
  @moduledoc """
  A person's own triggers in the terminal (root #1235): `/triggers` lists the ones a yes of
  theirs turned on, each with whether it is on and when it runs next, its last run and what
  a run may spend; `/trigger off|on|remove NAME` changes one at the plane as them, and
  anybody else's is refused with the plane's sentence. `/proposal` with nothing open says how
  what a yes in this session turned on stands. A plane from before them says so, and a
  session on this computer has none to list.
  """

  use ExUnit.Case, async: false

  import Troupe.RemoteHelpers
  import Troupe.TestHelpers
  import Troupe.TUIHelpers

  alias Troupe.Client.OwnTriggers
  alias Troupe.FakeRemote

  @mine %{
    "id" => "trg-1",
    "team" => "eng",
    "name" => "rerun-weekly-numbers",
    "principal" => "svc:eng/own-alice",
    "enabled" => true,
    "cron" => "0 6 * * 1",
    "next_run_at" => "2026-11-30T06:00:00Z",
    "last_run" => %{
      "fired_at" => "2026-11-23T06:00:00Z",
      "state" => "done",
      "session_id" => "s-run"
    },
    "budget_micros" => 1_000_000,
    "session_id" => "s-prop",
    "artifact_id" => "art-weekly",
    "mine" => true
  }

  @theirs %{
    "id" => "trg-2",
    "team" => "eng",
    "name" => "nightly",
    "principal" => "svc:eng/nightly",
    "enabled" => true,
    "mine" => false
  }

  defp on_a_pod(remote_opts) do
    events = [%{"type" => "llm_response", "data" => FakeRemote.said("first line")}]
    session = FakeRemote.session(id: "s-prop", profile: "build", team: "eng", events: events)
    {remote, url} = start_remote!([sessions: [session]] ++ remote_opts)
    sid = attach!(connect!(remote, url), "s-prop")
    {pid, _screen} = start_tui(sid)
    eventually(fn -> user_state(pid).commands != [] end)
    {remote, pid}
  end

  defp say(pid, line) do
    paste(pid, line)
    press(pid, "enter")
  end

  defp noticed?(pid, text), do: Enum.any?(user_state(pid).model.notices, &(&1 =~ text))

  test "/triggers lists the person's own, and /trigger switches one off and on and removes it" do
    {remote, pid} = on_a_pod(own_triggers: [@mine, @theirs])

    say(pid, "/triggers")

    eventually(fn ->
      noticed?(
        pid,
        "rerun-weekly-numbers in eng, rerun of a session: on, cron 0 6 * * 1 (UTC), next Mon 30 Nov 06:00 UTC; last ran Mon 23 Nov 06:00 UTC: finished; up to $1.00 a run, as you"
      )
    end)

    refute noticed?(pid, "nightly in eng")

    say(pid, "/proposal")

    eventually(fn ->
      noticed?(
        pid,
        "nothing is proposed in this session now; turned on here: rerun-weekly-numbers in eng, rerun of a session: on"
      )
    end)

    say(pid, "/trigger off rerun-weekly-numbers")

    eventually(fn ->
      noticed?(pid, "rerun-weekly-numbers in eng, rerun of a session: off; last ran")
    end)

    assert {"trigger.own.disable", %{"trigger" => "rerun-weekly-numbers"}} in FakeRemote.calls(
             remote
           )

    say(pid, "/trigger on eng/rerun-weekly-numbers")

    eventually(fn ->
      noticed?(
        pid,
        "rerun-weekly-numbers in eng, rerun of a session: on, cron 0 6 * * 1 (UTC), next"
      )
    end)

    say(pid, "/trigger off nightly")

    eventually(fn ->
      noticed?(
        pid,
        "not switched off: eng/nightly runs as svc:eng/nightly, not as your own principal"
      )
    end)

    say(pid, "/trigger remove rerun-weekly-numbers")

    eventually(fn ->
      noticed?(pid, "rerun-weekly-numbers of eng is removed; its runs' sessions stay")
    end)

    say(pid, "/triggers")
    eventually(fn -> noticed?(pid, "no triggers of yours") end)

    say(pid, "/trigger pause it")

    eventually(fn ->
      noticed?(pid, "/trigger off NAME, /trigger on NAME or /trigger remove NAME")
    end)
  end

  # Run now (root #1490): the person does not wait for its time.
  test "/trigger run NAME runs one now, and says why where it does not start" do
    {remote, pid} = on_a_pod(own_triggers: [@mine, @theirs])

    say(pid, "/trigger run rerun-weekly-numbers")

    eventually(fn ->
      noticed?(
        pid,
        "rerun-weekly-numbers started, in session s-ran-rerun-weekly-numbers; /triggers shows how its run goes"
      )
    end)

    assert {"trigger.own.run", %{"trigger" => "rerun-weekly-numbers"}} in FakeRemote.calls(remote)

    say(pid, "/triggers")
    eventually(fn -> noticed?(pid, "last ran Tue 8 Dec 09:00 UTC: running") end)

    say(pid, "/trigger run eng/rerun-weekly-numbers")

    eventually(fn ->
      noticed?(
        pid,
        "eng/rerun-weekly-numbers did not start: a run of it is still going, and a trigger of yours runs one at a time"
      )
    end)

    say(pid, "/trigger off rerun-weekly-numbers")
    eventually(fn -> noticed?(pid, "rerun-weekly-numbers in eng, rerun of a session: off") end)
    say(pid, "/trigger run rerun-weekly-numbers")

    eventually(fn ->
      noticed?(
        pid,
        "rerun-weekly-numbers did not start: it is switched off; switch it on to run it"
      )
    end)

    say(pid, "/trigger run nightly")

    eventually(fn ->
      noticed?(pid, "nightly did not start: eng/nightly runs as svc:eng/nightly")
    end)
  end

  test "/trigger runs NAME lists runs with counts and the report" do
    run = %{
      "fired_at" => "2026-12-08T09:00:00Z",
      "state" => "done",
      "outcome" => "done",
      "problems" => 1,
      "actions" => [
        %{
          "server" => "mail",
          "tool" => "send",
          "ok" => 7,
          "failed" => 1,
          "refused" => 0,
          "stopped" => 0
        },
        %{
          "server" => "mail",
          "tool" => "search",
          "ok" => 1,
          "failed" => 0,
          "refused" => 0,
          "stopped" => 0
        }
      ],
      "finish" => %{"summary" => "I forwarded everything"}
    }

    {remote, pid} = on_a_pod(own_triggers: [Map.put(@mine, "runs", [run])])

    say(pid, "/trigger runs rerun-weekly-numbers")

    eventually(fn -> noticed?(pid, "Tue 8 Dec 09:00 UTC: finished, 1 failed call") end)

    eventually(fn ->
      noticed?(pid, "what it did, counted by Troupe: mail: send 7 done, 1 failed; search 1 done")
    end)

    eventually(fn -> noticed?(pid, "the agent reported: I forwarded everything") end)

    assert {"trigger.own.runs", %{"trigger" => "rerun-weekly-numbers", "limit" => 10}} in FakeRemote.calls(
             remote
           )
  end

  test "/trigger runs on a plane from before them says so" do
    {_remote, pid} = on_a_pod([])

    say(pid, "/trigger runs rerun-weekly-numbers")

    eventually(fn -> noticed?(pid, "this plane does not let you change your own triggers yet") end)
  end

  test "a plane from before run now says so" do
    {_remote, pid} = on_a_pod([])

    say(pid, "/trigger run rerun-weekly-numbers")

    eventually(fn ->
      noticed?(
        pid,
        "rerun-weekly-numbers did not start: this plane does not run a trigger of yours by hand yet"
      )
    end)
  end

  describe "a prompt of the person's own on a schedule" do
    setup do
      on_exit(fn -> Application.delete_env(:troupe, :edit_file) end)
    end

    # The editor the person has: what it is given is kept, and it leaves `write.(text)`.
    defp editor(write) do
      test = self()

      Application.put_env(:troupe, :edit_file, fn path ->
        given = File.read!(path)
        send(test, {:given, given})
        File.write!(path, write.(given))
        :ok
      end)
    end

    @profile %{
      "name" => "code",
      "health" => "ok",
      "capacity" => %{"free" => 3, "total" => 4},
      "teams" => ["eng"],
      "agents" => [%{"name" => "build"}, %{"name" => "plan"}],
      "rules" => [
        %{"tool" => "web_fetch", "pattern" => nil, "access" => "allow", "from" => "profile"},
        %{"tool" => "shell", "pattern" => "git push *", "access" => "ask", "from" => "profile"}
      ]
    }

    test "/trigger new opens the fields in the editor and puts what it leaves" do
      editor(fn given ->
        given
        |> String.replace(~r/^name: .*$/m, "name: morning-prs")
        |> String.replace(~r/^budget: .*$/m, "budget: 2.50")
        |> String.replace(~r/^allow: .*$/m, "allow: web_fetch")
        |> Kernel.<>("Summarise the night's pull requests.\n")
      end)

      {remote, pid} = on_a_pod(own_triggers: [@mine], profiles: [@profile])
      say(pid, "/trigger new")

      assert_receive {:given, given}, 5_000
      assert given =~ "team: eng"
      assert given =~ "profile: code"
      assert given =~ "cron: 0 7 * * 1-5"
      assert given =~ "budget: 1.00"
      assert given =~ "# agent: one code offers (build, plan), or empty for its default"
      assert given =~ "of what code allows: web_fetch\n"
      refute given =~ "git push"

      eventually(fn ->
        noticed?(pid, "made: morning-prs in eng, a prompt of yours: on, cron 0 7 * * 1-5 (UTC)")
      end)

      assert {"trigger.own.put",
              %{
                "team" => "eng",
                "name" => "morning-prs",
                "profile" => "code",
                "agent" => nil,
                "cron" => "0 7 * * 1-5",
                "prompt" => "Summarise the night's pull requests.",
                "budget_micros" => 2_500_000,
                "allow" => ["web_fetch"]
              }} in FakeRemote.calls(remote)

      # `/triggers` marks it, and the rerun not.
      say(pid, "/triggers")
      eventually(fn -> noticed?(pid, "morning-prs in eng, a prompt of yours: on") end)
      assert noticed?(pid, "rerun-weekly-numbers in eng, rerun of a session: on")

      editor(&String.replace(&1, ~r/---\n.*\z/s, "---\nOnly the merged ones.\n"))
      say(pid, "/trigger edit morning-prs")
      assert_receive {:given, again}, 5_000
      assert again =~ "# name and team stay as they are: this edits eng/morning-prs"
      assert again =~ "Summarise the night's pull requests."
      eventually(fn -> noticed?(pid, "saved: morning-prs in eng, a prompt of yours") end)

      assert Enum.any?(
               FakeRemote.calls(remote),
               &match?(
                 {"trigger.own.put",
                  %{"name" => "morning-prs", "prompt" => "Only the merged ones."}},
                 &1
               )
             )
    end

    test "says the plane's refusal, a rerun is not edited, and a file left empty makes nothing" do
      editor(&(&1 <> "Go.\n"))
      refusal = "shell(git push x): the profile code asks before shell(git push *)"

      {_remote, pid} =
        on_a_pod(own_triggers: [@mine], profiles: [@profile], own_trigger_refusal: refusal)

      say(pid, "/trigger new")
      eventually(fn -> noticed?(pid, "not made: " <> refusal) end)

      say(pid, "/trigger edit rerun-weekly-numbers")

      eventually(fn ->
        noticed?(pid, "rerun-weekly-numbers reruns a report a session of yours published")
      end)

      editor(fn _given -> "" end)
      say(pid, "/trigger new")
      eventually(fn -> noticed?(pid, "nothing made: the file was left empty") end)
    end
  end

  test "a document reads back as the put it is" do
    text =
      OwnTriggers.document(nil, [%{"name" => "code", "teams" => ["eng"], "agents" => ["build"]}], [
        "web_fetch"
      ])

    filled =
      text
      |> String.replace("name: \n", "name: nightly\n")
      |> String.replace("allow: \n", "allow: web_fetch, shell(ls)\n")
      |> Kernel.<>("Look.\n")

    assert {:ok,
            %{
              "name" => "nightly",
              "team" => "eng",
              "profile" => "code",
              "agent" => nil,
              "cron" => "0 7 * * 1-5",
              "budget_micros" => 1_000_000,
              "allow" => ["web_fetch", "shell(ls)"],
              "prompt" => "Look."
            }} = OwnTriggers.read(filled, nil)

    assert OwnTriggers.read("# only comments\n---\n", nil) == :empty

    assert {:error, "budget is dollars above nothing, such as 1.50"} =
             OwnTriggers.read(String.replace(filled, "budget: 1.00", "budget: lots"), nil)

    assert {:ok, %{"name" => "kept", "team" => "eng"}} =
             OwnTriggers.read(filled, %{"name" => "kept", "team" => "eng"})
  end

  test "a plane from before them says so" do
    {_remote, pid} = on_a_pod([])

    say(pid, "/triggers")
    eventually(fn -> noticed?(pid, "this plane does not let you change your own triggers yet") end)

    say(pid, "/trigger off rerun-weekly-numbers")

    eventually(fn ->
      noticed?(pid, "not switched off: this plane does not let you change your own triggers yet")
    end)
  end

  test "the words" do
    assert OwnTriggers.line(%{@mine | "enabled" => false, "next_run_at" => nil, "last_run" => nil}) ==
             "rerun-weekly-numbers in eng, rerun of a session: off; not run yet; up to $1.00 a run, as you"

    assert OwnTriggers.line(%{
             @mine
             | "last_run" => %{
                 "fired_at" => "2026-11-23T06:00:00Z",
                 "state" => "skipped",
                 "reason" => "one at a time"
               }
           }) =~ "last ran Mon 23 Nov 06:00 UTC: skipped, one at a time"

    assert OwnTriggers.parse("remove eng/rerun") == {:ok, {:remove, "eng/rerun"}}
    assert OwnTriggers.parse("new") == {:ok, :new}
    assert OwnTriggers.parse("run eng/rerun") == {:ok, {:run, "eng/rerun"}}

    assert OwnTriggers.ran("rerun", %{
             "state" => "skipped",
             "run" => %{"reason" => "rerun allows 1 run at once (concurrency), and one is going"}
           }) ==
             {:error,
              "rerun did not start: rerun allows 1 run at once (concurrency), and one is going"}

    assert OwnTriggers.parse("edit morning-prs") == {:ok, {:edit, "morning-prs"}}
    assert {:error, _} = OwnTriggers.parse("off")
    assert OwnTriggers.not_here() =~ "a session on the platform"
  end
end
