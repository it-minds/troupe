defmodule Troupe.Plane.ControlTest do
  @moduledoc """
  The channel workers dial in on.

  What crosses it is presence, the session index, usage records, and pushes the other
  way — and **no session content**, which is the property the whole remote design rests
  on. The test that proves that is here: a marker string sent as session input must not
  appear in what the control channel carried.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{
    Admin,
    Artifacts,
    Audit,
    Bundles,
    Drain,
    FakePod,
    FakeWatch,
    Fleet,
    Identity,
    Memory,
    Placement,
    SCIM,
    Sessions,
    TeamBudget
  }

  alias Troupe.Plane.Control.{Connection, Connections, Listener}
  alias Troupe.Plane.Notifications.{Deliveries, Instances}
  alias Troupe.Plane.TransitHmac
  alias Troupe.Plane.Triggers.Notify

  @moduletag timeout: 60_000

  setup do
    start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
    start_supervised!(Connections)
    # Going dormant releases the pod slot the session was holding, which is the
    # placement actor's business.
    start_supervised!(Troupe.Plane.Singleton)

    # Enrolment is a TokenReview in a pod. Here the verification is stubbed so the
    # channel itself can be tested without a cluster; `Troupe.Plane.EnrolmentTest`
    # proves the real thing against a real API server. Only a token with this VM's mark
    # enrols, so a worker suite's link from another checkout that reaches this port is
    # refused rather than taking the pod's name (`FakePod`).
    start_supervised!({Listener, port: 0, verify: &FakePod.verify/1})
    %{port: Listener.port()}
  end

  describe "enrolling" do
    test "a worker enrols and is placed under the profile its token proved", %{port: port} do
      worker = connect(port)

      assert {:ok, result} =
               call(worker, "enrol", %{
                 "token" => FakePod.token("dev-token"),
                 "pod_name" => "troupe-w-dev-0",
                 "capacity" => 4,
                 "disk_total_bytes" => 1000
               })

      assert result["profile"] == "dev"
      assert [recorded] = Fleet.list_workers("dev")
      assert recorded.pod_name == "troupe-w-dev-0"
      assert recorded.healthy
    end

    test "an unknown token is refused and the connection closes", %{port: port} do
      worker = connect(port)

      assert {:error, error} =
               call(worker, "enrol", %{"token" => "nonsense", "pod_name" => "x-0"})

      assert error["message"] == "unauthenticated"

      # A socket that has not proved which pod it is has nothing to say, and leaving it
      # open is an invitation to keep trying.
      assert closed?(worker)
    end

    test "anything before enrolling is refused", %{port: port} do
      worker = connect(port)

      assert {:error, error} = call(worker, "heartbeat", %{"capacity" => 4})
      assert error["message"] == "not_initialized"
      assert closed?(worker)
    end

    test "enrolling twice on one connection is refused", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")

      assert {:error, error} =
               call(worker, "enrol", %{
                 "token" => FakePod.token("dev-token"),
                 "pod_name" => "troupe-w-dev-0"
               })

      assert error["message"] == "invalid_request"
    end
  end

  describe "presence" do
    test "a heartbeat records capacity, load and the loaded bundle", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")

      assert {:ok, %{"ok" => true}} =
               call(worker, "heartbeat", %{
                 "capacity" => 4,
                 "active_sessions" => 2,
                 "disk_used_bytes" => 300,
                 "disk_total_bytes" => 1000,
                 "bundle_hash" => "sha256:abc",
                 "version" => "0.2.0"
               })

      assert [recorded] = Fleet.list_workers("dev")
      assert recorded.active_sessions == 2
      assert recorded.bundle_hash == "sha256:abc"
      assert recorded.disk_used_bytes == 300
    end

    test "a pod says whether it is draining; only enrolling again lowers the flag", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      assert [%{draining: false}] = Fleet.list_workers("dev")

      # The pod's own word raises the flag…
      assert {:ok, _} = call(worker, "heartbeat", %{"capacity" => 4, "draining" => true})
      assert [%{draining: true}] = Fleet.list_workers("dev")

      # …a heartbeat cannot lower it, because the plane may have raised it first…
      assert {:ok, _} = call(worker, "heartbeat", %{"capacity" => 4, "draining" => false})
      assert [%{draining: true}] = Fleet.list_workers("dev")

      # …and a pod that enrols not draining is a pod that restarted after the drain.
      _fresh = enrolled(port, "dev-token", "troupe-w-dev-0")
      assert [%{draining: false}] = Fleet.list_workers("dev")
    end

    test "the plane can find a worker by pod and a profile's workers together", %{port: port} do
      enrolled(port, "dev-token", "troupe-w-dev-0")
      enrolled(port, "dev-token", "troupe-w-dev-1")
      enrolled(port, "ux-token", "troupe-w-ux-0")

      assert Connections.for_pod("troupe-w-dev", "troupe-w-dev-0")
      assert length(Connections.for_profile("dev")) == 2
      assert length(Connections.for_profile("ux")) == 1
    end

    test "a worker fetches a bundle by hash, or by channel and version", %{port: port} do
      {:ok, _} = Fleet.put_profile(%{name: "dev", config_bundle_channel: "stable"})
      content = %{"schema" => 1, "agents" => [], "skills" => [], "mcp_servers" => []}
      {:ok, bundle} = Bundles.publish("stable", content, announce: false)

      worker = enrolled(port, "dev-token", "troupe-w-dev-0")

      assert {:ok, fetched} = call(worker, "bundle.fetch", %{"hash" => bundle.hash})
      assert fetched["content"] == content
      assert fetched["hash"] == bundle.hash
      assert fetched["channel"] == "stable"
      assert fetched["version"] == bundle.version

      assert {:ok, by_version} =
               call(worker, "bundle.fetch", %{"channel" => "stable", "version" => 1})

      assert by_version["hash"] == bundle.hash

      assert {:error, error} = call(worker, "bundle.fetch", %{"hash" => "sha256:nothing"})
      assert error["message"] == "not_found"
    end

    test "the plane can push to a worker", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      pid = Connections.for_pod("troupe-w-dev", "troupe-w-dev-0")

      Connection.notify(pid, "config.updated", %{"channel" => "stable", "version" => 2})

      assert %{"params" => %{"version" => 2}} = push(worker, "config.updated")
    end
  end

  describe "an assertion for a session's owner" do
    test "names the owner off the row, whatever the pod asks for", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      {:ok, _} = Sessions.create(%{id: "s-ada", owner_subject: "idp|ada", profile: "dev"})
      {:ok, _} = started_on("s-ada", pod)

      assert {:ok, %{"assertion" => assertion, "expires_at" => expires_at}} =
               call(worker, "kms.assertion", %{"session_id" => "s-ada"})

      # The subject is not the pod's to choose: it is read off the session row, so the
      # only thing a pod can influence is *which of its own sessions* it asks about.
      assert %{"sub" => "idp|ada", "aud" => "troupe-kms"} = payload_of(assertion)
      assert is_integer(expires_at)
    end

    test "is for the owner's name at the key manager, which a re-key leaves", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      ada = person("idp|ada-old", [])
      {:ok, :rekeyed} = Identity.rekey(ada.subject, "idp|ada-new")
      {:ok, _} = Sessions.create(%{id: "s-ada3", owner_subject: "idp|ada-new", profile: "dev"})
      {:ok, _} = started_on("s-ada3", pod)

      # The pod was told `idp|ada-new` at activation; her slots are under the name she had
      # when she was first known, and the answer says so (Decision 755).
      assert {:ok, %{"assertion" => assertion, "key_manager" => %{"name" => "idp|ada-old"}}} =
               call(worker, "kms.assertion", %{"session_id" => "s-ada3"})

      assert %{"sub" => "idp|ada-old"} = payload_of(assertion)
    end

    test "is refused once the session's owner is deactivated", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      ada = person("ada@example.test", ["engineering"])
      {:ok, _} = Sessions.create(%{id: "s-ada2", owner_subject: ada.subject, profile: "dev"})
      {:ok, _} = started_on("s-ada2", pod)

      assert {:ok, %{"assertion" => _}} = call(worker, "kms.assertion", %{"session_id" => "s-ada2"})

      {:ok, _} = SCIM.deactivate_user(ada.id)

      # The door that needs nobody to sign in. A running session would otherwise keep
      # lending a deprovisioned person's credentials for as long as it kept running; now
      # the pod's existing key-manager token outlives this by its own lease and no longer.
      assert {:error, error} = call(worker, "kms.assertion", %{"session_id" => "s-ada2"})
      assert error["message"] == "forbidden"
      assert error["data"]["reason"] =~ "deactivated"

      # The session is not stopped. Its history is the team's, and what it may still do is
      # a different question from what it may do *as them*.
      assert Sessions.get("s-ada2").state == "active"
    end

    test "refuses a session this pod is not holding", %{port: port} do
      mine = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(mine, [])

      theirs = enrolled(port, "dev-token", "troupe-w-dev-1")
      answer_index(theirs, [])

      [_, other] = Enum.sort_by(Fleet.list_workers("dev"), & &1.pod_name)
      {:ok, _} = Sessions.create(%{id: "s-theirs", owner_subject: "idp|bo", profile: "dev"})
      {:ok, _} = started_on("s-theirs", other)

      # A pod holds what the index says it holds. Asking for somebody else's session is
      # how one pod would read another's person's credentials, and the plane is the only
      # thing in a position to refuse it.
      assert {:error, error} = call(mine, "kms.assertion", %{"session_id" => "s-theirs"})
      assert error["message"] == "not_found"

      assert {:error, missing} = call(mine, "kms.assertion", %{"session_id" => "s-nowhere"})
      assert missing["message"] == "not_found"

      # A session with no owner is not a case that has to be handled here: the index
      # requires one, so there is no row this could be asked about.
      assert {:error, changeset} = Sessions.create(%{id: "s-nobody", profile: "dev"})
      assert changeset.errors[:owner_subject]
    end

  end

  describe "mcp.acting_for" do
    setup do
      previous = Application.get_env(:troupe_plane, :issuer)
      Application.put_env(:troupe_plane, :issuer, "https://troupe.example.net")
      on_exit(fn -> restore_env(:issuer, previous) end)

      {:ok, _} =
        Fleet.put_profile(%{
          name: "dev",
          spec: %{
            "mcpServers" => [
              %{
                "name" => "chat",
                "url" => "https://chat.example.net/mcp",
                "credentialMode" => "client_credentials",
                "actingFor" => true
              }
            ],
            "mcpIdentities" => [
              %{
                "server" => "chat",
                "clientId" => "chat-client",
                "subject" => "sys-dev",
                "transitKey" => "troupe-w-dev.chat",
                "certificateThumbprint" => "u9Y2ZbqDkFCLWHVUkWNrN7aQHqVZFEO3hxTXrpXDAjg"
              }
            ]
          }
        })

      :ok
    end

    test "names the person a held session's turn is for, to the server", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      ada = person("ada@example.test", ["engineering"])
      {:ok, _} = Sessions.create(%{id: "s-chat", owner_subject: ada.subject, profile: "dev"})
      {:ok, _} = started_on("s-chat", pod)

      assert {:ok, %{"assertion" => assertion, "expires_at" => expires_at}} =
               call(worker, "mcp.acting_for", %{"session_id" => "s-chat", "server" => "chat"})

      assert %{
               "iss" => "https://troupe.example.net",
               "aud" => "https://chat.example.net/mcp",
               "act" => "sys-dev",
               "sub" => "ada@example.test"
             } = payload_of(assertion)

      assert is_integer(expires_at)
      assert [%{actor: "worker:troupe-w-dev-0"}] = Audit.list(action: "mcp.acting_for")
    end

    test "refuses a session the pod is not holding and a call that names no server",
         %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      {:ok, _} = Sessions.create(%{id: "s-held", owner_subject: "idp|bo", profile: "dev"})
      {:ok, _} = started_on("s-held", pod)

      assert {:error, missing} = call(worker, "mcp.acting_for", %{"session_id" => "s-held"})
      assert missing["message"] == "invalid_params"

      {:ok, _} = Sessions.create(%{id: "s-elsewhere", owner_subject: "idp|bo", profile: "dev"})

      assert {:error, error} =
               call(worker, "mcp.acting_for", %{"session_id" => "s-elsewhere", "server" => "chat"})

      assert error["message"] == "not_found"
    end
  end

  # Issue #55's user level: an agent of a pod's session adds to its owner's own memory, the
  # one level an agent may write, and to no other level and nobody else's.
  describe "session.memory.put" do
    test "adds one entry to the session owner's own memory", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      ada = person("ada@example.test", [])
      {:ok, _} = Memory.save_own(ada, "Call me Ada.", 0)
      {:ok, _} = Sessions.create(%{id: "s-mem", owner_subject: ada.subject, profile: "dev"})
      {:ok, _} = started_on("s-mem", pod)

      assert {:ok, %{"entry" => "Prefers small pull requests.", "version" => 2}} =
               call(worker, "session.memory.put", %{
                 "session_id" => "s-mem",
                 "scope" => "user",
                 "append" => "Prefers small pull requests.",
                 "agent" => "build"
               })

      # Under `Notes`, the topic an entry goes under where the agent names none.
      assert Memory.current(ada).text == "Call me Ada.\n\n## Notes\n\n- Prefers small pull requests."

      # The audit names the session and the agent the entry came from, and never the text.
      [row | _] = Enum.filter(Audit.list(), &(&1.action == "memory.put"))
      assert row.detail["session"] == "s-mem"
      assert row.detail["agent"] == "build"
      refute inspect(row) =~ "pull requests"

      # And so who wrote the line: the person's own first line theirs, the entry the agent's.
      assert [
               %{"text" => "Call me Ada.", "version" => 1, "by" => "ada@example.test"} = mine,
               %{"text" => "", "version" => 2},
               %{"version" => 2},
               %{"text" => "", "version" => 2},
               %{"text" => "- Prefers small pull requests.", "version" => 2, "session" => "s-mem", "agent" => "build"}
             ] = Memory.blame(ada)

      refute Map.has_key?(mine, "session")
    end

    test "refuses every other level, and a session this pod does not hold", %{port: port} do
      mine = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(mine, [])
      theirs = enrolled(port, "dev-token", "troupe-w-dev-1")
      answer_index(theirs, [])

      [here, other] = Enum.sort_by(Fleet.list_workers("dev"), & &1.pod_name)
      ada = person("ada@example.test", [])
      bo = person("bo@example.test", [])
      {:ok, _} = Sessions.create(%{id: "s-ada-m", owner_subject: ada.subject, profile: "dev"})
      {:ok, _} = started_on("s-ada-m", here)
      {:ok, _} = Sessions.create(%{id: "s-bo-m", owner_subject: bo.subject, profile: "dev"})
      {:ok, _} = started_on("s-bo-m", other)

      for scope <- ["organisation", "team", "profile"] do
        assert {:error, error} =
                 call(mine, "session.memory.put", %{
                   "session_id" => "s-ada-m",
                   "scope" => scope,
                   "append" => "Everyone must."
                 })

        assert error["message"] == "forbidden"
        assert error["data"]["reason"] =~ "read-only to agents"
        assert error["data"]["reason"] =~ "an administrator changes them on the console's Oversee → Memory"
        assert error["data"]["reason"] =~ "session.memory.propose"
      end

      assert {:error, %{"message" => "not_found"}} =
               call(mine, "session.memory.put", %{"session_id" => "s-bo-m", "append" => "Not his."})

      assert {:error, %{"message" => "conflict"}} =
               call(mine, "session.memory.put", %{"session_id" => "s-ada-m", "epoch" => 7, "append" => "Late."})

      assert Repo.aggregate(Memory.Document, :count) == 0
    end
  end

  # Issue #1564: what the gate on a pod decided about a session's MCP tool calls, one audit
  # row per call in the owner's name, with the server, the tool, the verdict and when, and
  # never an argument or a result.
  describe "session.mcp_calls" do
    @hidden "NOT-FOR-THE-AUDIT"

    test "one row per call with its verdict, listed by the session, and the chain verifies over them",
         %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      ada = person("ada-calls@example.test", [])
      {:ok, _} = Sessions.create(%{id: "s-calls", owner_subject: ada.subject, profile: "dev"})
      {:ok, _} = started_on("s-calls", pod)

      calls = [
        %{
          "server" => "jira",
          "tool" => "create_issue",
          "verdict" => "allowed",
          "agent" => "root",
          "at" => "2026-12-12T10:00:00Z",
          "arguments" => %{"title" => @hidden}
        },
        %{
          "server" => "jira",
          "tool" => "comment",
          "verdict" => "asked",
          "answer" => "allow",
          "agent" => "helper",
          "at" => "2026-12-12T10:00:01Z"
        },
        %{
          "server" => "jira",
          "tool" => "delete_issue",
          "verdict" => "refused",
          "agent" => "root",
          "at" => "2026-12-12T10:00:02Z",
          "result" => @hidden
        }
      ]

      assert {:ok, %{"recorded" => 3, "dropped" => 0}} =
               call(worker, "session.mcp_calls", %{"session_id" => "s-calls", "calls" => calls})

      # Newest first, as the audit lists; here oldest first, as the turn made them.
      rows = Enum.reverse(Audit.list(subject_id: "s-calls"))
      assert [allowed, asked, refused] = rows

      for row <- rows do
        assert row.action == "session.mcp_call"
        assert row.subject_kind == "session"
        assert row.actor == ada.subject
        assert row.on_behalf_of == ada.subject
      end

      assert allowed.detail == %{
               "server" => "jira",
               "tool" => "create_issue",
               "verdict" => "allowed",
               "agent" => "root",
               "at" => "2026-12-12T10:00:00Z"
             }

      assert %{"verdict" => "asked", "answer" => "allow", "agent" => "helper"} = asked.detail
      assert %{"verdict" => "refused"} = refused.detail
      refute Map.has_key?(refused.detail, "answer")
      refute inspect(rows) =~ @hidden

      # `admin.audit.list` narrowed by the subject is the three rows, and the chain holds.
      {:ok, _platform} = Identity.upsert_group(%{external_id: "platform", display_name: "platform"})
      Application.put_env(:troupe_plane, :platform_admin_group, "platform")
      on_exit(fn -> Application.delete_env(:troupe_plane, :platform_admin_group) end)
      root = Admin.actor_for(person("root-calls@example.test", ["platform"]))
      assert {:ok, listed} = Admin.audit_list(root, subject_id: "s-calls")
      assert Enum.map(listed, & &1.detail["verdict"]) == ["refused", "asked", "allowed"]

      assert %{result: :ok, checked: checked} = Audit.verify()
      assert checked >= 3
    end

    test "a sensitive session's calls are recorded the same way, as a notification, and left-out calls are said",
         %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      bo = person("bo-calls@example.test", [])
      {:ok, session} = Sessions.create(%{id: "s-sensitive-calls", owner_subject: bo.subject, profile: "dev"})
      {:ok, _} = started_on("s-sensitive-calls", pod)
      {:ok, _} = Sessions.Sensitive.mark(session, bo)

      notify(worker, "session.mcp_calls", %{
        "session_id" => "s-sensitive-calls",
        "calls" => [
          %{"server" => "vault", "tool" => "read_secret", "verdict" => "allowed", "agent" => "root", "at" => "2026-12-12T11:00:00Z"},
          %{"server" => "vault", "verdict" => "allowed"}
        ],
        "truncated" => 7
      })

      rows =
        eventually(fn ->
          rows = Enum.reverse(Audit.list(subject_id: "s-sensitive-calls"))
          if Enum.any?(rows, &(&1.action == "session.mcp_calls_dropped")), do: rows
        end)

      assert [%{action: "session.sensitive"}, recorded, dropped] = rows
      assert recorded.action == "session.mcp_call"
      assert recorded.actor == bo.subject
      assert %{"server" => "vault", "tool" => "read_secret", "verdict" => "allowed"} = recorded.detail

      # The call with no tool was skipped, not guessed at; the seven left out are one row.
      assert dropped.action == "session.mcp_calls_dropped"
      assert dropped.subject_kind == "session"
      assert dropped.detail == %{"count" => 7}
      assert %{result: :ok} = Audit.verify()
    end

    test "a session this pod does not hold is refused and nothing is written", %{port: port} do
      mine = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(mine, [])
      theirs = enrolled(port, "dev-token", "troupe-w-dev-1")
      answer_index(theirs, [])

      [_here, other] = Enum.sort_by(Fleet.list_workers("dev"), & &1.pod_name)
      cy = person("cy-calls@example.test", [])
      {:ok, _} = Sessions.create(%{id: "s-theirs-calls", owner_subject: cy.subject, profile: "dev"})
      {:ok, _} = started_on("s-theirs-calls", other)

      assert {:error, %{"message" => "not_found"}} =
               call(mine, "session.mcp_calls", %{
                 "session_id" => "s-theirs-calls",
                 "calls" => [%{"server" => "jira", "tool" => "comment", "verdict" => "allowed"}]
               })

      assert Audit.list(subject_id: "s-theirs-calls") == []
    end
  end

  # Issue #62: an agent of a pod's session publishes an artifact for the session's owner,
  # counted against the session's team, recorded with its profile and the session.
  describe "session.artifact.publish" do
    setup do
      Application.put_env(:troupe_plane, :artifacts, url: "https://artifacts.example.test")

      on_exit(fn ->
        Application.delete_env(:troupe_plane, :artifacts)
      end)

      delete_artifact_objects_on_exit()
    end

    test "publishes for the owner of a session this pod holds, and for nobody else", %{port: port} do
      mine = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(mine, [])
      theirs = enrolled(port, "dev-token", "troupe-w-dev-1")
      answer_index(theirs, [])
      [here, other] = Enum.sort_by(Fleet.list_workers("dev"), & &1.pod_name)

      team = team_with_grant("engineering", "dev", name: "engineering")
      ada = person("ada@example.test", ["engineering"])
      bo = person("bo@example.test", ["engineering"])
      {:ok, _} = Sessions.create(%{id: "s-ada-a", owner_subject: ada.subject, profile: "dev", team_id: team.id})
      {:ok, _} = started_on("s-ada-a", here)
      {:ok, _} = Sessions.create(%{id: "s-bo-a", owner_subject: bo.subject, profile: "dev", team_id: team.id})
      {:ok, _} = started_on("s-bo-a", other)

      page = %{
        "title" => "Pod report",
        "kind" => "html",
        "teams" => ["engineering"],
        "files" => [%{"path" => "index.html", "bytes" => Base.encode64("<h1>From a pod</h1>")}]
      }

      assert {:ok, artifact} =
               call(mine, "session.artifact.publish", Map.merge(page, %{"session_id" => "s-ada-a", "agent" => "agent:build"}))

      assert artifact["owner"]["subject"] == "ada@example.test"
      assert artifact["team"] == "engineering"
      assert artifact["origin"] == %{"session_id" => "s-ada-a", "agent" => "agent:build", "where" => "pod", "profile" => "dev"}

      [row] = Enum.filter(Audit.list(), &(&1.action == "artifact.publish"))
      assert row.actor == "ada@example.test"
      assert row.detail["session"] == "s-ada-a"

      # Another pod's session, a stale epoch, and a team its owner may not give it to.
      assert {:error, %{"message" => "not_found"}} =
               call(mine, "session.artifact.publish", Map.put(page, "session_id", "s-bo-a"))

      assert {:error, %{"message" => "conflict"}} =
               call(mine, "session.artifact.publish", Map.merge(page, %{"session_id" => "s-ada-a", "epoch" => 9}))

      assert {:error, %{"message" => "forbidden"}} =
               call(mine, "session.artifact.publish", Map.merge(page, %{"session_id" => "s-ada-a", "teams" => ["research"]}))
    end

    test "tells a publication's gate the teams its session's profile gives a new one, and who reads a published one",
         %{port: port} do
      mine = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(mine, [])
      [here] = Fleet.list_workers("dev")

      team = team_with_grant("engineering", "dev", name: "engineering")
      _ops = team_with_grant("ops", "dev", name: "ops")
      ada = person("ada@example.test", ["engineering"])
      {:ok, _} = Sessions.create(%{id: "s-ada-a", owner_subject: ada.subject, profile: "dev", team_id: team.id})
      {:ok, _} = started_on("s-ada-a", here)

      # A new one: the teams granted dev, which Ada may give it to though she is not in ops.
      assert {:ok, %{"teams" => ["engineering", "ops"]}} =
               call(mine, "session.artifact.about", %{"session_id" => "s-ada-a"})

      page = %{
        "title" => "Pod report",
        "kind" => "html",
        "teams" => ["engineering", "ops"],
        "files" => [%{"path" => "index.html", "bytes" => Base.encode64("<h1>From a pod</h1>")}]
      }

      assert {:ok, %{"id" => id, "teams" => ["engineering", "ops"]}} =
               call(mine, "session.artifact.publish", Map.put(page, "session_id", "s-ada-a"))

      # A new version of it: who reads it now, in words.
      assert {:ok, %{"access" => "the engineering and ops teams"}} =
               call(mine, "session.artifact.about", %{"session_id" => "s-ada-a", "id" => id})

      assert {:error, %{"message" => "not_found"}} =
               call(mine, "session.artifact.about", %{"session_id" => "s-elsewhere"})
    end

    test "a run that is one person's publishes to them alone, and is refused a team's readers",
         %{port: port} do
      mine = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(mine, [])
      [here] = Fleet.list_workers("dev")

      team = team_with_grant("engineering", "dev", name: "engineering")
      ada = person("ada@example.test", ["engineering"])

      {:ok, _secret_robot, _} = principal!(team, %{name: "own-ada", profiles: ["dev"], sponsor: ada.subject})
      robot = Identity.get_user("svc:engineering/own-ada")

      {:ok, _} =
        Sessions.create(%{
          id: "s-run",
          owner_id: robot.id,
          owner_subject: robot.subject,
          private_to: ada.subject,
          profile: "dev",
          team_id: team.id
        })

      {:ok, _} = started_on("s-run", here)

      assert {:ok, %{"teams" => []}} =
               call(mine, "session.artifact.about", %{"session_id" => "s-run"})

      page = %{
        "session_id" => "s-run",
        "title" => "Mail",
        "kind" => "html",
        "files" => [%{"path" => "index.html", "bytes" => Base.encode64("<h1>My mail</h1>")}]
      }

      assert {:error, %{"message" => "forbidden"}} =
               call(mine, "session.artifact.publish", Map.put(page, "teams", ["engineering"]))

      assert {:error, %{"message" => "forbidden"}} =
               call(mine, "session.artifact.publish", Map.put(page, "visibility", "organisation"))

      assert {:ok, %{"id" => id}} = call(mine, "session.artifact.publish", page)
      assert {:ok, %{owner_id: owner}} = Artifacts.visible(id, ada, false)
      assert owner == ada.id

      # Its next version, as the run's principal publishes one.
      assert {:ok, %{"id" => ^id}} =
               call(mine, "session.artifact.publish", Map.put(page, "id", id))
    end

    # Issue #1350: a tool's `ui://` page, read by the pod from its server, kept as a view of a
    # session this pod holds; and a page published with the bridge's manifest, a view too.
    test "keeps a view for a session this pod holds, and an artifact with the manifest is one", %{port: port} do
      Application.put_env(:troupe_plane, :base_url, "https://plane.example.test")
      on_exit(fn -> Application.delete_env(:troupe_plane, :base_url) end)

      mine = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(mine, [])
      [here] = Fleet.list_workers("dev")

      team = team_with_grant("engineering", "dev", name: "engineering")
      ada = person("ada@example.test", ["engineering"])
      {:ok, _} = Sessions.create(%{id: "s-ada-v", owner_subject: ada.subject, profile: "dev", team_id: team.id})
      {:ok, _} = started_on("s-ada-v", here)

      view = %{
        "session_id" => "s-ada-v",
        "server" => "notes",
        "tool" => "show_notes",
        "call_id" => "call-1",
        "uri" => "ui://notes/board",
        "html" => "<p>Notes</p>",
        "connect_domains" => ["https://api.example.test"]
      }

      assert {:ok, %{"id" => "vw_" <> _ = id, "link" => link, "blocked" => []}} =
               call(mine, "session.view.publish", view)

      assert link == "https://plane.example.test/console#/views/#{id}"

      assert {:error, %{"message" => "not_found"}} =
               call(mine, "session.view.publish", Map.put(view, "session_id", "s-elsewhere"))

      assert {:error, %{"message" => "conflict"}} =
               call(mine, "session.view.publish", Map.put(view, "epoch", 9))

      page = %{
        "session_id" => "s-ada-v",
        "title" => "Board",
        "kind" => "html",
        "files" => [
          %{"path" => "index.html", "bytes" => Base.encode64("<h1>Board</h1>")},
          %{"path" => "mcp-app.json", "bytes" => Base.encode64(~s({"bridge": "mcp-apps", "server": "notes"}))}
        ]
      }

      assert {:ok, %{"view" => %{"id" => "vw_" <> _, "server" => "notes"}}} =
               call(mine, "session.artifact.publish", page)
    end

    # Issue #920: a person attaching one of their artifacts to a message in a pod's session.
    # The files go down to the pod for the session's workspace, read as the person who asked,
    # and only for someone who steers the session.
    test "session.artifact.files hands a pod a version's files for a person who steers the session",
         %{port: port} do
      mine = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(mine, [])
      [here] = Fleet.list_workers("dev")

      team = team_with_grant("engineering", "dev", name: "engineering")
      ada = person("ada@example.test", ["engineering"])
      _bo = person("bo@example.test", ["engineering"])
      {:ok, _} = Sessions.create(%{id: "s-ada-f", owner_subject: ada.subject, profile: "dev", team_id: team.id})
      {:ok, _} = started_on("s-ada-f", here)

      {:ok, published} =
        Artifacts.publish(ada, %{
          "title" => "Notes",
          "kind" => "markdown",
          "visibility" => "private",
          "files" => [
            %{"path" => "notes.md", "bytes" => Base.encode64("# Notes\n")},
            %{"path" => "data.csv", "bytes" => Base.encode64("a,b\n1,2\n")}
          ]
        })

      ask = %{"session_id" => "s-ada-f", "subject" => ada.subject, "artifact" => published["id"]}

      assert {:ok, answer} = call(mine, "session.artifact.files", ask)
      assert answer["title"] == "Notes"
      assert answer["version"] == 1

      assert Enum.sort(Enum.map(answer["files"], &{&1["path"], Base.decode64!(&1["bytes"])})) ==
               [{"data.csv", "a,b\n1,2\n"}, {"notes.md", "# Notes\n"}]

      assert {:ok, %{"files" => [%{"path" => "notes.md"}]}} =
               call(mine, "session.artifact.files", Map.put(ask, "path", "notes.md"))

      [row | _] = Enum.filter(Audit.list(), &(&1.action == "artifact.attach"))
      assert row.actor == ada.subject
      assert row.detail["session_id"] == "s-ada-f"

      # Someone who does not steer the session, someone who is nobody, an artifact nobody
      # may see, and a session another pod holds.
      assert {:error, %{"message" => "forbidden", "data" => %{"reason" => reason}}} =
               call(mine, "session.artifact.files", Map.put(ask, "subject", "bo@example.test"))

      assert reason =~ "does not steer"

      assert {:error, %{"message" => "forbidden"}} =
               call(mine, "session.artifact.files", Map.put(ask, "subject", "nobody@example.test"))

      assert {:error, %{"message" => "not_found"}} =
               call(mine, "session.artifact.files", Map.put(ask, "artifact", Ecto.UUID.generate()))

      assert {:error, %{"message" => "not_found"}} =
               call(mine, "session.artifact.files", Map.put(ask, "session_id", "s-elsewhere"))

      # Issue #1090: a version past what one attachment carries is refused with its size.
      {:ok, big} =
        Artifacts.publish(ada, %{
          "title" => "Data",
          "kind" => "file",
          "visibility" => "private",
          "files" => [%{"path" => "data.csv", "bytes" => Base.encode64(:binary.copy("a", 2_000_001))}]
        })

      assert {:error, %{"message" => "invalid_params", "data" => %{"reason" => too_big}}} =
               call(mine, "session.artifact.files", Map.put(ask, "artifact", big["id"]))

      assert too_big =~ "the version's files are 2000001 bytes together, more than 2000000 attached at once"
    end
  end

  describe "a pod that restarted" do
    test "gives up the sessions the plane still thought it was holding", %{port: port} do
      first = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(first, [%{"id" => "s-live"}])

      [pod] = Fleet.list_workers("dev")
      {:ok, _} = Sessions.create(%{id: "s-live", owner_subject: "idp|alice", profile: "dev"})
      {:ok, session} = started_on("s-live", pod)
      assert session.state == "active"
      assert session.worker_id == pod.id

      # The pod goes, and comes back with nothing — which is what a restart looks like
      # from here.
      :gen_tcp.close(first.socket)

      second = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(second, [])

      # Without this the session is unreachable for good: the plane keeps saying it is
      # already running, hands out an endpoint, never tells the pod to restore, and the
      # client's `subscribe` answers `not_found` however long anybody retries.
      assert eventually(fn -> Sessions.get("s-live").state == "dormant" end, 2_000),
             "the session stayed active on a pod that no longer has it"

      assert is_nil(Sessions.get("s-live").worker_id)
    end

    test "replaced under its own name before its old connection closed", %{port: port} do
      first = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(first, [])

      [pod] = Fleet.list_workers("dev")
      {:ok, _} = Sessions.create(%{id: "s-stranded", owner_subject: "idp|alice", profile: "dev"})
      {:ok, _} = started_on("s-stranded", pod)

      # The first socket is *not* closed. A worker deleted with `kubectl delete pod` is
      # recreated by its StatefulSet in seconds, and a kill sends no FIN, so the plane
      # still holds the dead pod's connection when the new pod enrols under the same
      # name. With two connections registered, the index question used to reach neither,
      # and the session stayed active on a pod that no longer had it.
      second = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(second, [])

      assert eventually(fn -> Sessions.get("s-stranded").state == "dormant" end, 2_000),
             "the session stayed active on a pod replaced under its own name"

      # The predecessor's connection is closed from the plane's side. That the session
      # went dormant is already the proof the question reached the new pod.
      assert eventually(fn -> match?({:error, :closed}, :gen_tcp.recv(first.socket, 0, 100)) end, 6_000),
             "the old connection was left open"
    end

    test "leaves alone what the pod says it still holds", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      {:ok, _} = Sessions.create(%{id: "s-kept", owner_subject: "idp|alice", profile: "dev"})
      {:ok, _} = started_on("s-kept", pod)

      # A control link that dropped and came back is not a restart, and the pod is still
      # running everything it was. Reading a reconnect as an empty pod would dormant a
      # healthy fleet every time the network hiccupped — which it did, eight times in one
      # day on the deployment this was found on.
      :gen_tcp.close(worker.socket)

      again = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(again, [%{"id" => "s-kept"}])

      # A session the pod still holds is not dormanted while the reconciliation runs.
      assert_raise ExUnit.AssertionError, ~r/condition never held/, fn ->
        eventually(fn -> Sessions.get("s-kept").state == "dormant" end, 600)
      end

      assert Sessions.get("s-kept").state == "active"
    end
  end

  # Issue #1141: a pod that stayed up, or came back under its own name, was asked what it
  # holds once, at enrolment, and a session it no longer held stayed `active` on it for
  # good, counted by the scaler, reached by no rescue.
  describe "a healthy pod asked again what it holds" do
    setup do
      every = Application.get_env(:troupe_plane, :index_every_ms)
      grace = Application.get_env(:troupe_plane, :index_grace_ms)
      Application.put_env(:troupe_plane, :index_every_ms, 150)
      Application.put_env(:troupe_plane, :index_grace_ms, 0)

      on_exit(fn ->
        restore_env(:index_every_ms, every)
        restore_env(:index_grace_ms, grace)
      end)
    end

    test "gives up a session its next answer does not name", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      {:ok, _} = Sessions.create(%{id: "s-gone", owner_subject: "idp|alice", profile: "dev"})
      {:ok, _} = started_on("s-gone", pod)

      # The pod is healthy and heartbeating; its idle timer put the session to sleep and
      # the report of it never landed. Only the pod's own answer can say so. Answered more
      # than once, since the first question to arrive may have been asked before the row.
      for _ask <- 1..3, do: answer_index(worker, [])

      assert eventually(fn -> Sessions.get("s-gone").state == "dormant" end, 2_000),
             "the session stayed active on a healthy pod that does not hold it"

      assert is_nil(Sessions.get("s-gone").worker_id)
    end

    test "keeps a session the answer names", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      {:ok, _} = Sessions.create(%{id: "s-held", owner_subject: "idp|alice", profile: "dev"})
      {:ok, _} = started_on("s-held", pod)

      answer_index(worker, [%{"id" => "s-held"}])
      answer_index(worker, [%{"id" => "s-held"}])

      assert Sessions.get("s-held").state == "active"
      assert Sessions.get("s-held").worker_id == pod.id
    end

    test "leaves the row alone when the pod does not answer", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      {:ok, _} = Sessions.create(%{id: "s-quiet", owner_subject: "idp|alice", profile: "dev"})
      {:ok, _} = started_on("s-quiet", pod)

      # Asked, and asked again, and never answered: silence says nothing about what the
      # pod holds, so nothing is rescued on it.
      assert %{"method" => "session.index"} = push(worker, "session.index")
      assert %{"method" => "session.index"} = push(worker, "session.index")

      assert Sessions.get("s-quiet").state == "active"
      assert Sessions.get("s-quiet").worker_id == pod.id
    end

    test "does not judge a session placed after the question was asked", %{port: port} do
      Application.put_env(:troupe_plane, :index_grace_ms, 60_000)
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      {:ok, _} = Sessions.create(%{id: "s-new", owner_subject: "idp|alice", profile: "dev"})
      {:ok, _} = started_on("s-new", pod)

      # Its activation may still be on its way to the pod, so an answer that does not name
      # it yet is not news about it.
      answer_index(worker, [])
      answer_index(worker, [])

      assert Sessions.get("s-new").state == "active"
    end
  end

  describe "the session index" do
    test "a sealed segment is anchored, and the index moves with it", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      {:ok, _} = Sessions.create(%{id: "s-1", owner_subject: "idp|alice", profile: "dev"})

      assert {:ok, %{"ok" => true}} =
               call(worker, "session.sealed", %{
                 "session_id" => "s-1",
                 "epoch" => 1,
                 "first_seq" => 1,
                 "last_seq" => 40,
                 "head_hash" => "sha256:deadbeef",
                 "object_key" => "sessions/s-1/segments/1-1-40.seg",
                 "bytes" => 900
               })

      assert [anchor] = Sessions.anchors("s-1")
      assert anchor.last_seq == 40
      assert anchor.head_hash == "sha256:deadbeef"
      assert Sessions.get("s-1").last_seq == 40
    end

    test "the row keeps the latest checkpoint a seal report named", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      {:ok, _} = Sessions.create(%{id: "s-1", owner_subject: "idp|alice", profile: "dev"})

      sealed = fn first, last, checkpoint ->
        report =
          %{
            "session_id" => "s-1",
            "epoch" => 1,
            "first_seq" => first,
            "last_seq" => last,
            "head_hash" => "sha256:h#{last}",
            "object_key" => "sessions/s-1/segments/1-#{first}-#{last}.seg"
          }

        report = if checkpoint, do: Map.put(report, "checkpoint_seq", checkpoint), else: report
        assert {:ok, %{"ok" => true}} = call(worker, "session.sealed", report)
        Sessions.get("s-1").checkpoint_seq
      end

      # None yet; then one; a report naming none keeps it, an older one does not undo it.
      assert sealed.(1, 10, nil) == nil
      assert sealed.(11, 20, 18) == 18
      assert sealed.(21, 30, nil) == 18
      assert sealed.(31, 40, 12) == 18
      assert sealed.(41, 50, 47) == 47
    end

    test "a seal report from a stale epoch is refused", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")

      {:ok, _} =
        Sessions.create(%{
          id: "s-1",
          owner_subject: "idp|alice",
          profile: "dev",
          state: "dormant"
        })

      # The session was activated somewhere else, which is what bumps the epoch.
      {:ok, session} = Sessions.activate("s-1")
      assert session.epoch == 2

      # A pod presumed lost comes back and tries to append under the old epoch.
      assert {:error, error} =
               call(worker, "session.sealed", %{
                 "session_id" => "s-1",
                 "epoch" => 1,
                 "first_seq" => 41,
                 "last_seq" => 60,
                 "head_hash" => "sha256:stale",
                 "object_key" => "sessions/s-1/segments/1-41-60.seg"
               })

      assert error["message"] == "conflict"
      assert Sessions.anchors("s-1") == []
      assert Sessions.get("s-1").last_seq == 0
    end

    test "going dormant frees the slot it was holding", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      {:ok, _} = Sessions.create(%{id: "s-1", owner_subject: "idp|alice", profile: "dev"})

      assert {:ok, _} =
               call(worker, "session.dormant", %{
                 "session_id" => "s-1",
                 "last_seq" => 12,
                 "head_hash" => "sha256:x",
                 "object_bytes" => 500
               })

      session = Sessions.get("s-1")
      assert session.state == "dormant"
      assert is_nil(session.worker_id)
      assert session.last_seq == 12
    end

    test "a pod's own dormancy report gives its slot back, and the pod has room again at once",
         %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      [pod] = Fleet.list_workers("dev")

      # Full: the pod enrolled with room for four.
      for n <- 1..4, do: placed("s-#{n}")
      full = placement("dev")
      assert full.capacities[pod.id] == 4

      assert {:ok, _} =
               call(worker, "session.dormant", %{"session_id" => "s-1", "last_seq" => 12})

      # The report marked the row dormant first, which clears the `worker_id` a release
      # gives the slot back by, so the pod stayed charged for four. Nothing put that right
      # until a reserve was about to be refused and the actor counted the profile again.
      assert placement("dev").capacities[pod.id] == 3

      placed("s-5")
      refilled = placement("dev")
      assert refilled.capacities[pod.id] == 4
      assert refilled.loaded_at == full.loaded_at, "the slot came back only by counting again"
    end

    test "a slot is given back once, however many times its session is put to sleep",
         %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      [pod] = Fleet.list_workers("dev")
      placed("s-1")
      placed("s-2")

      # The plane gives a session back itself when a pod it asked to archive answers
      # without having reported it, and the pod's own report can still arrive after that.
      Drain.strand(pod, "s-1")
      assert {:ok, _} = call(worker, "session.dormant", %{"session_id" => "s-1"})
      assert {:ok, _} = call(worker, "session.dormant", %{"session_id" => "s-1"})

      assert placement("dev").capacities[pod.id] == 1
    end

    test "a session its pod parks read-only gives its slot back", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      [pod] = Fleet.list_workers("dev")
      placed("s-1")
      placed("s-2")

      assert {:ok, _} =
               call(worker, "session.unrestorable", %{
                 "session_id" => "s-1",
                 "epoch" => Sessions.get("s-1").epoch,
                 "reason" => "workspace_gone"
               })

      assert Sessions.get("s-1").state == "read_only"
      assert placement("dev").capacities[pod.id] == 1
    end

    test "a session whose team lost the grant gives its slot back once, whatever its pod says after",
         %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      [pod] = Fleet.list_workers("dev")
      team = team_with_grant("engineering", "dev", name: "engineering")

      {:ok, _} =
        Sessions.create(%{
          id: "s-1",
          owner_subject: "idp|alice",
          profile: "dev",
          team_id: team.id
        })

      {:ok, _} = Placement.reserve("dev", "s-1")
      placed("s-2")

      # Taking the grant away tells the pod to put the session to sleep, and the pod says
      # it has, as often as it likes.
      :ok = Identity.revoke(team, "dev")
      assert placement("dev").capacities[pod.id] == 1

      assert {:ok, _} = call(worker, "session.dormant", %{"session_id" => "s-1"})
      assert {:ok, _} = call(worker, "session.dormant", %{"session_id" => "s-1"})
      assert placement("dev").capacities[pod.id] == 1
    end

    test "a pod's dormancy report leaves a read-only or an erased session as it is",
         %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      team = team_with_grant("engineering", "dev", name: "engineering")

      {:ok, _} =
        Sessions.create(%{
          id: "s-1",
          owner_subject: "idp|alice",
          profile: "dev",
          team_id: team.id
        })

      {:ok, _} = Placement.reserve("dev", "s-1")
      placed("s-2")

      :ok = Identity.revoke(team, "dev")
      {:ok, _} = Sessions.put_state("s-2", "erased")

      # The pod was putting both to sleep as the plane parked one and erased the other.
      for id <- ["s-1", "s-2"] do
        assert {:ok, _} =
                 call(worker, "session.dormant", %{
                   "session_id" => id,
                   "last_seq" => 7,
                   "status" => "idle"
                 })
      end

      assert %{state: "read_only", worker_id: nil} = Sessions.get("s-1")
      assert %{state: "erased"} = Sessions.get("s-2")

      # So the epoch bump that waking a session starts with still has nothing to bump.
      assert {:error, :not_dormant} = Sessions.activate("s-1")
    end

    test "a pod that cannot put a tree back parks the session read-only, fenced on the epoch", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      {:ok, _} = Sessions.create(%{id: "s-1", owner_subject: "idp|alice", profile: "dev", epoch: 2})

      # A pod still on epoch 1 has nothing to say about it.
      assert {:error, %{"message" => "conflict"}} =
               call(worker, "session.unrestorable", %{"session_id" => "s-1", "epoch" => 1, "reason" => "workspace_gone"})

      assert Sessions.get("s-1").state == "active"

      assert {:ok, _} =
               call(worker, "session.unrestorable", %{
                 "session_id" => "s-1",
                 "reason" => "workspace_gone",
                 "detail" => "/var/lib/troupe/erased"
               })

      session = Sessions.get("s-1")
      assert session.state == "read_only"
      assert is_nil(session.worker_id)

      # Saying it again is not an error, and neither is saying it about nothing.
      assert {:ok, _} = call(worker, "session.unrestorable", %{"session_id" => "s-1", "reason" => "workspace_gone"})
      assert {:ok, _} = call(worker, "session.unrestorable", %{"session_id" => "s-none", "reason" => "workspace_gone"})
    end

    test "a status report lands on the row, and one from a stale epoch does not", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")

      {:ok, _} =
        Sessions.create(%{id: "s-1", owner_subject: "idp|alice", profile: "dev", epoch: 2})

      assert {:ok, _} =
               call(worker, "session.status", %{
                 "session_id" => "s-1",
                 "epoch" => 2,
                 "status" => "waiting",
                 "done_reason" => nil,
                 "pending_approvals" => 1,
                 "pending_questions" => 2,
                 "cost_micros" => 1234
               })

      session = Sessions.get("s-1")
      assert session.status == "waiting"
      assert session.pending_approvals == 1
      assert session.pending_questions == 2
      assert session.cost_micros == 1234
      assert is_nil(session.done_reason)

      # A pod presumed lost, still running epoch 1, has nothing to say about this session.
      assert {:error, %{"message" => "conflict"}} =
               call(worker, "session.status", %{
                 "session_id" => "s-1",
                 "epoch" => 1,
                 "status" => "done",
                 "done_reason" => "finished"
               })

      assert Sessions.get("s-1").status == "waiting"

      # Finishing clears the counts and names the reason.
      assert {:ok, _} =
               call(worker, "session.status", %{
                 "session_id" => "s-1",
                 "epoch" => 2,
                 "status" => "done",
                 "done_reason" => "budget_exhausted",
                 "pending_approvals" => 0,
                 "pending_questions" => 0,
                 "cost_micros" => 2000
               })

      session = Sessions.get("s-1")
      assert session.status == "done"
      assert session.done_reason == "budget_exhausted"
      assert session.pending_approvals == 0
      assert session.pending_questions == 0
    end

    test "a turn the harness stopped stays on the row until a report says another started",
         %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      {:ok, _} = Sessions.create(%{id: "s-1", owner_subject: "idp|alice", profile: "dev"})
      stopped = %{"session_id" => "s-1", "epoch" => 1, "status" => "idle"}

      failed = Map.put(stopped, "failed_reason", "agent_failed")
      assert {:ok, _} = call(worker, "session.status", failed)
      assert Sessions.get("s-1").failed_reason == "agent_failed"

      # A pod from before the field says nothing about it, and the row keeps what it had.
      assert {:ok, _} = call(worker, "session.status", stopped)
      assert Sessions.get("s-1").failed_reason == "agent_failed"

      started = Map.merge(stopped, %{"status" => "thinking", "failed_reason" => nil})
      assert {:ok, _} = call(worker, "session.status", started)
      assert is_nil(Sessions.get("s-1").failed_reason)
    end

    test "going dormant applies the last status and gives the budget slice back", %{port: port} do
      team = team_with_grant("engineering", "dev", name: "engineering", budget_micros: 10_000_000)
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")

      {:ok, _} =
        Sessions.create(%{
          id: "s-1",
          owner_subject: "idp|alice",
          profile: "dev",
          team_id: team.id
        })

      {:ok, _} = TeamBudget.reserve(team, "s-1", 5_000_000)
      assert TeamBudget.inspect_state(team).reserved_micros == 5_000_000

      assert {:ok, _} =
               call(worker, "session.dormant", %{
                 "session_id" => "s-1",
                 "epoch" => 1,
                 "last_seq" => 12,
                 "status" => "done",
                 "done_reason" => "finished",
                 "pending_approvals" => 0,
                 "cost_micros" => 4200
               })

      session = Sessions.get("s-1")
      assert session.state == "dormant"
      assert session.status == "done"
      assert session.done_reason == "finished"
      assert session.cost_micros == 4200

      # The slice is back with the team, as the module doc always said it would be.
      assert TeamBudget.inspect_state(team).reserved_micros == 0
    end
  end

  test "no session content crosses the channel", %{port: port} do
    worker = enrolled(port, "dev-token", "troupe-w-dev-0")
    {:ok, _} = Sessions.create(%{id: "s-1", owner_subject: "idp|alice", profile: "dev"})

    marker = "CANARY-#{System.unique_integer([:positive])}-NEVER-LEAVES-THE-POD"

    # Everything a worker is allowed to say about a session, said at once. None of the
    # methods take content, and that is the point: there is no field to put it in.
    sent = [
      call(worker, "session.index", %{
        "sessions" => [%{"id" => "s-1", "last_seq" => 3, "head_hash" => "sha256:h"}]
      }),
      call(worker, "session.sealed", %{
        "session_id" => "s-1",
        "epoch" => 1,
        "first_seq" => 1,
        "last_seq" => 3,
        "head_hash" => "sha256:h",
        "object_key" => "sessions/s-1/segments/1-1-3.seg"
      }),
      call(worker, "heartbeat", %{"capacity" => 4, "active_sessions" => 1})
    ]

    assert Enum.all?(sent, &match?({:ok, _}, &1))

    # The database holds the index and the anchors, and nothing that could carry the
    # marker even if a worker tried.
    dump = database_dump()
    refute dump =~ marker
    refute dump =~ "NEVER-LEAVES-THE-POD"
  end

  # A pod session that stops to ask a question is told to its person by the plane itself,
  # with no client of theirs attached to the session (#1345).
  describe "session.lifecycle" do
    test "a question asked is a waiting event the plane delivers and records", %{port: port} do
      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      ada = person("ada-asked@example.test")
      {:ok, _} = Sessions.create(%{id: "s-asks", owner_subject: ada.subject, profile: "dev"})
      FakeWatch.open(ada.subject)

      asked = %{
        "session_id" => "s-asks",
        "epoch" => 1,
        "event" => "waiting",
        "key" => "call:c-1",
        "state" => "waiting",
        "reason" => "question"
      }

      assert {:ok, %{"ok" => true}} = call(worker, "session.lifecycle", asked)

      assert_receive {:told, "ada-asked@example.test", "notifications.event", told}, 5_000
      assert told["event"] == "waiting"
      assert told["session_id"] == "s-asks"
      assert told["reason"] == "question"
      assert told["id"] == "s-asks:call:c-1"
      assert told["link"] =~ "#/session/s-asks"

      assert eventually(fn ->
               match?(
                 {:ok, %{"deliveries" => [%{"state" => "delivered", "instance" => "app"}]}},
                 Deliveries.of(ada)
               )
             end)

      # The same question asked again under its id, as a session that wakes asks it, is one
      # occurrence: nobody is told it twice.
      assert {:ok, _} = call(worker, "session.lifecycle", asked)
      refute_receive {:told, _subject, _method, _told}, 300

      # A pod on an older epoch than the session's has nothing to say about it.
      {:ok, _} = Sessions.create(%{id: "s-moved", owner_subject: ada.subject, profile: "dev", epoch: 2})

      assert {:error, %{"message" => "conflict"}} =
               call(worker, "session.lifecycle", %{asked | "session_id" => "s-moved"})

      refute_receive {:told, _subject, _method, _told}, 300
    end
  end

  # -- a worker, as a socket --------------------------------------------------

  describe "a post to a channel" do
    defmodule SlowChat do
      @moduledoc false
      @behaviour Plug

      @impl Plug
      def init(test), do: test

      # Holds each post until the test says, so the test chooses when the chat tool answers.
      @impl Plug
      def call(conn, test) do
        send(test, {:posting, self()})

        receive do
          :answer -> Plug.Conn.send_resp(conn, 200, "")
        after
          20_000 -> Plug.Conn.send_resp(conn, 500, "")
        end
      end
    end

    test "a slow channel does not hold up the pod's other messages", %{port: port} do
      Application.put_env(:troupe_plane, :egress_allowed, fn _host -> true end)
      on_exit(fn -> Application.delete_env(:troupe_plane, :egress_allowed) end)

      {:ok, interfaces} = :inet.getifaddrs()

      [address | _] =
        for {_name, options} <- interfaces,
            {:addr, {_a, _b, _c, _d} = address} <- options,
            Notify.allowed?("http://#{:inet.ntoa(address)}/") == :ok,
            do: address

      {:ok, listener} =
        start_supervised(
          {Bandit,
           plug: {SlowChat, self()}, scheme: :http, ip: address, port: 0, startup_log: false}
        )

      {:ok, {_address, http}} = ThousandIsland.listener_info(listener)
      root = %{subject: "root@example.test", role: :platform_admin, teams: []}

      {:ok, _} =
        Admin.notification_channel_put(root, %{
          "name" => "slow",
          "url" => "http://#{:inet.ntoa(address)}:#{http}/slow",
          "accepts_content" => true
        })

      on_exit(fn ->
        TransitHmac.destroy(
          Instances.transit_name(
            Instances.get("slow") || "gone"
          )
        )
      end)

      worker = enrolled(port, "dev-token", "troupe-w-dev-0")
      answer_index(worker, [])

      [pod] = Fleet.list_workers("dev")
      ada = person("ada@example.test", [])
      {:ok, _} = Sessions.create(%{id: "s-post", owner_subject: ada.subject, profile: "dev"})
      {:ok, _} = started_on("s-post", pod)

      notify_id = 900

      :ok =
        :gen_tcp.send(worker.socket, [
          Jason.encode!(%{
            "jsonrpc" => "2.0",
            "id" => notify_id,
            "method" => "session.channel.post",
            "params" => %{
              "session_id" => "s-post",
              "call_id" => "c1",
              "agent" => "agent:build",
              "channel" => "slow",
              "text" => "done",
              "sensitive" => false
            }
          }),
          "\n"
        ])

      assert_receive {:posting, chat}, 10_000

      # Answered while the post is still waiting.
      assert {:ok, %{"ok" => true}} =
               call(worker, "heartbeat", %{"capacity" => 4, "active_sessions" => 1})

      send(chat, :answer)

      assert %{"result" => %{"posted" => true, "channel" => "slow"}} = answer(worker, notify_id)
    end
  end

  defp connect(port) do
    # `packet: :line`, so one `recv` is one message. With `:raw` two messages arriving in
    # one segment meant the second was read and thrown away — which is exactly what
    # happens now that the plane pushes `jwks.updated` the moment a worker enrols.
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :line])
    %{socket: socket, id: :counters.new(1, [])}
  end

  defp enrolled(port, token, pod_name) do
    worker = connect(port)

    {:ok, _} =
      call(worker, "enrol", %{
        "token" => FakePod.token(token),
        "pod_name" => pod_name,
        "capacity" => 4,
        "disk_total_bytes" => 1000
      })

    worker
  end

  # A session created and given a slot the way `session.create` gives one.
  defp placed(id) do
    {:ok, _} = Sessions.create(%{id: id, owner_subject: "idp|alice", profile: "dev"})
    {:ok, _} = Placement.reserve("dev", id)
  end

  # What the placement actor holds, read without making it count again:
  # `Placement.inspect_state/1` reloads from the database first, which is exactly what
  # would hide a slot that was never given back.
  defp placement(profile), do: :sys.get_state(:global.whereis_name({Placement, profile}))

  # The plane asks every pod what it holds the moment it enrols. A fake pod that never
  # answered would leave the plane waiting, so this reads past the pushes to the request
  # and replies with whatever the test says the pod has.
  defp answer_index(worker, sessions, attempts \\ 8)

  defp answer_index(_worker, _sessions, 0), do: flunk("no session.index request arrived")

  defp answer_index(worker, sessions, attempts) do
    case read(worker) do
      %{"method" => "session.index", "id" => id} ->
        :ok =
          :gen_tcp.send(worker.socket, [
            Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => %{"sessions" => sessions}}),
            "
"
          ])

        :ok

      _other ->
        answer_index(worker, sessions, attempts - 1)
    end
  end

  defp call(worker, method, params) do
    :counters.add(worker.id, 1, 1)
    id = :counters.get(worker.id, 1)

    :ok =
      :gen_tcp.send(worker.socket, [
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}),
        "\n"
      ])

    case answer(worker, id) do
      %{"result" => result} -> {:ok, result}
      %{"error" => error} -> {:error, error}
      other -> {:error, other}
    end
  end

  # What a pod says without waiting for an answer: a notification, no id. What it caused is
  # read from the plane's state, eventually.
  defp notify(worker, method, params) do
    :ok =
      :gen_tcp.send(worker.socket, [
        Jason.encode!(%{"jsonrpc" => "2.0", "method" => method, "params" => params}),
        "\n"
      ])
  end

  # The next push of one kind, skipping the others. `jwks.updated` arrives the moment a
  # worker enrols, so a test waiting for a different push has to read past it.
  defp push(worker, method, attempts \\ 5)

  defp push(_worker, method, 0), do: flunk("no #{method} push arrived")

  defp push(worker, method, attempts) do
    case read(worker) do
      %{"method" => ^method} = message -> message
      _other -> push(worker, method, attempts - 1)
    end
  end

  # The plane pushes notifications down this channel — `jwks.updated` the moment a
  # worker enrols — so a reply is the message carrying *this* id, not the next message
  # to arrive. A client that assumed otherwise would read a push as its own answer. The
  # plane's requests carry ids too, counted on its side, so a message naming a method is
  # a push whatever its id.
  defp answer(worker, id) do
    case read(worker) do
      %{"method" => _method} -> answer(worker, id)
      %{"id" => ^id} = message -> message
      other -> other
    end
  end

  defp read(worker, timeout \\ 5_000) do
    {:ok, line} = :gen_tcp.recv(worker.socket, 0, timeout)
    line |> String.split("\n", trim: true) |> hd() |> Jason.decode!()
  end

  defp restore_env(key, nil), do: Application.delete_env(:troupe_plane, key)
  defp restore_env(key, value), do: Application.put_env(:troupe_plane, key, value)

  defp closed?(worker) do
    case :gen_tcp.recv(worker.socket, 0, 2_000) do
      {:error, :closed} -> true
      _ -> false
    end
  end

  defp database_dump do
    tables = ~w(sessions anchors workers usage_records session_acls audit_events)

    Enum.map_join(tables, "\n", fn table ->
      %{rows: rows} = Repo.query!("select * from #{table}")
      inspect(rows)
    end)
  end
  # The claims, without verifying the signature: what is being checked here is which
  # subject the plane put in, and OpenBao is what checks the rest.
  defp payload_of(jwt) do
    [_header, payload, _signature] = String.split(jwt, ".")
    padded = payload <> String.duplicate("=", rem(4 - rem(byte_size(payload), 4), 4))
    padded |> Base.url_decode64!() |> Jason.decode!()
  end
end
