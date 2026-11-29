defmodule Troupe.Plane.SessionAgentMoveTest do
  @moduledoc """
  A session parked because its pod would not run it as its agent can be brought back (#1267).
  Its owner, or an administrator, moves it to an agent its profile offers now, and it is
  asleep again, woken by the next open as that agent; an administrator moves every session
  on a profile across a renamed agent at once. Each move is audited with who, from and to.
  The administrator's listing says which agent each session runs as and why it stopped, and
  a bundle's preview counts the sessions a new document would leave without their agent.
  """

  use Troupe.Plane.DataCase, async: false

  import Ecto.Query

  alias Troupe.Plane.{Admin, Audit, Bundles, FakePod, Fleet, Harness, Repo, Sessions}
  alias Troupe.Plane.Admin.API
  alias Troupe.Plane.Control.{Connections, Listener}

  @moduletag timeout: 60_000

  @root %{subject: "root", role: :platform_admin, teams: []}

  setup do
    start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
    start_supervised!(Connections)
    start_supervised!(Troupe.Plane.Singleton)
    start_supervised!({Listener, port: 0, verify: &FakePod.verify/1})

    team = team_with_grant("engineering", "dev", name: "engineering", budget_micros: 0)
    ada = person("ada@example.test", ["engineering"])
    bea = person("bea@example.test", ["engineering"])

    # The bundle offered pr-reviewer; the version published since renames it triager.
    {:ok, _v1} = Bundles.publish("stable", bundle(["pr-reviewer"]), announce: false)
    {:ok, v2} = Bundles.publish("stable", bundle(["triager"]), announce: false)

    {:ok, _profile} =
      Fleet.put_profile(%{name: "dev", config_bundle_channel: "stable", replicas: 1, spec: %{}})

    %{port: Listener.port(), team: team, ada: ada, bea: bea, current: v2.version}
  end

  describe "the owner" do
    test "moves a parked session to an agent the profile offers, and the next open wakes it so",
         context do
      _pod = FakePod.enrol(context.port, "dev-token", "troupe-w-dev-0")
      session = parked!(context)

      assert {:ok, moved} = set(session, "triager", context.ada)
      assert moved["state"] == "dormant"
      assert moved["agent"] == "triager"
      assert moved["failed_reason"] == nil

      row = Sessions.get(session.id)
      assert row.state == "dormant"
      # Pinned to the version that offered pr-reviewer, it is owed the one offering triager.
      assert row.bundle_raise_to == context.current
      assert row.bundle_raise_by == context.ada.subject

      assert [audit] = audited(session)
      assert audit.actor == context.ada.subject

      assert %{"from" => "pr-reviewer", "to" => "triager", "via" => "owner", "raised_to" => raised} =
               audit.detail

      assert raised == context.current

      assert {:ok, _opened} = open(session, context.ada)
      assert_receive {:pushed, "session.activate", pushed}, 5_000
      assert pushed["agent"] == "triager"
      assert pushed["bundle_version"] == context.current
      # It ran: its log has its first input, and nothing is sent again.
      refute Map.has_key?(pushed, "prompt")
    end

    test "moves a session that never ran, and its first start sends the prompt it waited with",
         context do
      _pod = FakePod.enrol(context.port, "dev-token", "troupe-w-dev-0")
      session = parked_unrun!(context, "write the failing test first")
      assert Sessions.get(session.id).pending_prompt == "write the failing test first"

      assert {:ok, moved} = set(session, "triager", context.ada)
      assert moved["state"] == "dormant"
      assert moved["has_prompt"] == true
      assert Sessions.get(session.id).pending_prompt == "write the failing test first"

      assert {:ok, _opened} = open(session, context.ada)
      assert_receive {:pushed, "session.activate", pushed}, 5_000
      assert pushed["agent"] == "triager"
      assert pushed["prompt"] == "write the failing test first"

      # Sent once: the log has it from here on.
      row = Sessions.get(session.id)
      assert row.pending_prompt == nil
      assert row.state == "active"
    end

    test "is refused an agent the profile does not offer, told the ones it does", context do
      session = parked!(context)

      assert {:error, error} = set(session, "pr-reviewer", context.ada)
      assert error.message == "invalid_params"
      assert error.data.field == "agent"
      assert "triager" in error.data.agents
      assert error.data.reason =~ "dev does not offer pr-reviewer; it offers triager"
      assert Sessions.get(session.id).state == "read_only"
      assert audited(session) == []
    end

    test "is refused for a session that is not parked for its agent", context do
      session = session!(context, state: "dormant", agent: "build")

      assert {:error, error} = set(session, "triager", context.ada)
      assert error.message == "conflict"
      assert Sessions.get(session.id).agent == "build"
    end

    test "alone may move it: a teammate who can see it is forbidden", context do
      session = parked!(context)

      assert {:error, error} = set(session, "triager", context.bea)
      assert error.message == "forbidden"
      assert Sessions.get(session.id).state == "read_only"
    end
  end

  test "a session waiting for a pod that is refused its agent is parked holding its prompt",
       context do
    refused = %{
      "code" => -32_602,
      "message" => "invalid_params",
      "data" => %{"reason" => "agent_not_here", "agent" => "pr-reviewer"}
    }

    _pod = FakePod.enrol(context.port, "dev-token", "troupe-w-dev-0", refuse: %{"session.activate" => refused})

    session = session!(context, state: "pending", agent: "pr-reviewer", prompt: "review the diff")

    assert {:error, %{message: "forbidden"}} = Harness.admit(Sessions.get(session.id))
    assert_receive {:pushed, "session.activate", _}, 5_000

    parked = Sessions.get(session.id)
    assert parked.state == "read_only"
    assert parked.failed_reason == "agent_not_here"
    assert parked.worker_id == nil
    assert parked.pending_prompt == "review the diff"

    assert {:ok, rows} = Admin.sessions_list(@root)
    assert Enum.find(rows, &(&1.id == session.id)).has_prompt == true
  end

  test "a session parked for its team's grant drops the prompt it waited with", context do
    session = session!(context, state: "pending", agent: "pr-reviewer", prompt: "review the diff")
    Troupe.Plane.Drain.park(Sessions.get(session.id))

    assert Sessions.get(session.id).pending_prompt == nil
  end

  test "opening a parked session names the agent that is gone and the ones to move to",
       context do
    session = parked!(context)

    assert {:error, error} = open(session, context.ada)
    assert error.message == "forbidden"
    assert error.data.failed_reason == "agent_not_here"
    assert error.data.agent == "pr-reviewer"
    assert "triager" in error.data.agents
    assert error.data.reason =~ "pr-reviewer is not an agent on dev any more"
    refute_receive {:pushed, "session.activate", _}, 200
  end

  describe "an administrator" do
    test "moves one parked session, audited as the administrator", context do
      session = parked!(context)

      assert {:ok, row} =
               API.call(
                 "admin.sessions.agent.set",
                 %{"session_id" => session.id, "agent" => "triager"},
                 @root
               )

      assert row.state == "dormant"
      assert row.agent == "triager"
      assert row.failed_reason == nil
      assert [audit] = audited(session)
      assert audit.actor == "root"
      assert %{"from" => "pr-reviewer", "to" => "triager", "via" => "admin"} = audit.detail
    end

    test "is refused an agent the profile does not offer", context do
      session = parked!(context)

      assert {:error, error} =
               API.call("admin.sessions.agent.set", %{"session_id" => session.id, "agent" => "gone"}, @root)

      assert error.message == "invalid_params"
      assert error.data.reason =~ "dev does not offer gone"
    end

    test "moves every session on a profile across a rename, and says how many", context do
      parked = parked!(context)
      asleep = session!(context, state: "dormant", agent: "pr-reviewer")
      waiting = session!(context, state: "pending", agent: "pr-reviewer")
      running = session!(context, state: "active", agent: "pr-reviewer")
      other = session!(context, state: "dormant", agent: "build")

      assert {:ok, answer} =
               API.call(
                 "admin.sessions.agent.move",
                 %{"profile" => "dev", "from" => "pr-reviewer", "to" => "triager"},
                 @root
               )

      assert %{moved: 3, running: 1, refused: []} = answer

      assert Sessions.get(parked.id).state == "dormant"

      for moved <- [parked, asleep, waiting] do
        row = Sessions.get(moved.id)
        assert row.agent == "triager"
        assert row.bundle_raise_to == context.current
        assert [%{detail: %{"via" => "bulk", "from" => "pr-reviewer"}}] = audited(moved)
      end

      assert Sessions.get(waiting.id).state == "pending"
      assert Sessions.get(running.id).agent == "pr-reviewer"
      assert Sessions.get(other.id).agent == "build"
      assert audited(running) == []
    end

    test "is refused a move to an agent the profile does not offer", context do
      _parked = parked!(context)

      assert {:error, error} =
               API.call(
                 "admin.sessions.agent.move",
                 %{"profile" => "dev", "from" => "pr-reviewer", "to" => "gone"},
                 @root
               )

      assert error.message == "invalid_params"
      assert error.data.field == "to"
    end

    test "sees each session's agent and why it stopped, and narrows the list by agent",
         context do
      parked = parked!(context)
      other = session!(context, state: "dormant", agent: "build")

      assert {:ok, rows} = Admin.sessions_list(@root)
      row = Enum.find(rows, &(&1.id == parked.id))
      assert row.agent == "pr-reviewer"
      assert row.failed_reason == "agent_not_here"

      assert {:ok, [only]} = API.call("admin.sessions.list", %{"filter" => %{"agent" => "pr-reviewer"}}, @root)
      assert only.id == parked.id
      refute only.id == other.id
    end

    test "is told by a bundle's preview and its publish how many sessions it strands", context do
      _parked = parked!(context)
      _asleep = session!(context, state: "dormant", agent: "triager")
      _default = session!(context, state: "dormant", agent: "build")

      assert {:ok, preview} = Admin.bundle_preview(@root, "stable", bundle(["fixer"]))
      # triager goes; pr-reviewer is gone already; build is a built-in the bundle keeps.
      assert preview.stranded == 2

      assert {:ok, kept} = Admin.bundle_preview(@root, "stable", bundle(["triager", "pr-reviewer"]))
      assert kept.stranded == 0

      assert {:ok, published} = Admin.bundle_publish(@root, "stable", bundle(["fixer"]))
      assert published.stranded == 2
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp as(user), do: %{user: user, platform_admin?: false}

  defp set(session, agent, user) do
    Harness.call("session.agent.set", %{"session_id" => session.id, "agent" => agent}, as(user))
  end

  defp open(session, user) do
    Harness.call("session.open", %{"session_id" => session.id, "mode" => "activate"}, as(user))
  end

  defp audited(session) do
    Repo.all(
      from(a in Audit.Event,
        where: a.action == "session.agent.set" and a.subject_id == ^session.id,
        order_by: a.inserted_at
      )
    )
  end

  # Parked as a wake its pod refused leaves it: read-only, saying why, as pr-reviewer on v1.
  defp parked!(context) do
    session = session!(context, state: "read_only", agent: "pr-reviewer")
    {:ok, _} = Sessions.put_status(session.id, %{"failed_reason" => "agent_not_here"})
    Sessions.get(session.id)
  end

  # A session that waited for a pod with its prompt and was parked for its agent before one
  # took it, as a refusing pod leaves it.
  defp parked_unrun!(context, prompt) do
    session = session!(context, state: "pending", agent: "pr-reviewer", prompt: prompt)
    {:ok, _} = Troupe.Plane.Sessions.read_only(session.id, keep_prompt: true)
    {:ok, _} = Sessions.put_status(session.id, %{"failed_reason" => "agent_not_here"})
    Sessions.get(session.id)
  end

  defp session!(context, opts) do
    {:ok, session} =
      Sessions.create(%{
        id: "s-move-#{System.unique_integer([:positive])}",
        owner_id: context.ada.id,
        owner_subject: context.ada.subject,
        team_id: context.team.id,
        profile: "dev",
        visibility: "team",
        state: Keyword.fetch!(opts, :state),
        agent: Keyword.get(opts, :agent),
        pending_prompt: Keyword.get(opts, :prompt),
        bundle_version: 1,
        bundle_channel: "stable",
        epoch: 1
      })

    session
  end

  defp bundle(primaries) do
    %{
      "schema" => 1,
      "agents" =>
        for name <- primaries do
          %{
            "name" => name,
            "definition" => "---\nmode: primary\ntools: [read_file]\n---\nReview."
          }
        end,
      "skills" => [],
      "mcp_servers" => []
    }
  end
end
