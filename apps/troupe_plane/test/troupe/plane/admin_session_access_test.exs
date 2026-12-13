defmodule Troupe.Plane.AdminSessionAccessTest do
  @moduledoc """
  `admin.session.access` and `admin.access.check` (#1563): which tools a session can reach,
  each with a verdict and the seven layers that decided it, composed on the plane from what
  it hands a pod; and the same for many sessions against one server, the exceptions first.
  Against the database only: no pod is needed, since nothing is called.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{Admin, Bundles, Fleet, Identity, Sessions}
  alias Troupe.Plane.Admin.{API, SessionAccess}
  alias Troupe.Plane.Sessions.Sensitive

  setup do
    Application.put_env(:troupe_plane, :platform_admin_group, "platform")
    Application.put_env(:troupe_plane, :egress_allowed, &String.ends_with?(&1, ".example.test"))

    on_exit(fn ->
      Application.delete_env(:troupe_plane, :platform_admin_group)
      Application.delete_env(:troupe_plane, :egress_allowed)
    end)

    {:ok, group} = Identity.upsert_group(%{external_id: "platform", display_name: "platform"})
    {:ok, _} = Identity.enable_team(group, %{name: "platform"})
    root = Admin.actor_for(person("root@example.test", ["platform"]))

    team = team_with_grant("engineering", "dev", name: "engineering")
    lead = person("lead@example.test", ["engineering"])
    {:ok, _} = Identity.add_team_admin(team, lead.subject, root.subject)

    other = team_with_grant("research", "dev", name: "research")
    other_lead = person("other-lead@example.test", ["research"])
    {:ok, _} = Identity.add_team_admin(other, other_lead.subject, root.subject)

    ada = person("ada@example.test", ["engineering"])

    {:ok, bundle} = Bundles.publish("stable", bundle(["search", "get"]), announce: false)

    {:ok, _} =
      Fleet.put_profile(%{
        name: "dev",
        config_bundle_channel: "stable",
        replicas: 1,
        spec: %{
          "permissions" => %{
            "ask" => ["mcp(tracker.get)"],
            "deny" => ["mcp(tracker.delete)", "web_fetch"]
          },
          "sensitive" => %{"deny" => ["mcp(notes)"], "markedBy" => ["mcp(tracker.search)"]},
          "egress" => %{"fqdns" => ["tracker.example.test", "notes.example.test"]}
        }
      })

    {:ok, session} =
      Sessions.create(%{
        id: "s-access",
        owner_subject: ada.subject,
        profile: "dev",
        team_id: team.id,
        bundle_channel: "stable",
        bundle_version: bundle.version
      })

    %{
      root: root,
      lead: Admin.actor_for(lead),
      other_lead: Admin.actor_for(other_lead),
      ada: ada,
      team: team,
      session: session,
      bundle: bundle
    }
  end

  defp bundle(tracker_tools) do
    %{
      "schema" => 1,
      "mcp_servers" => [
        %{
          "name" => "tracker",
          "url" => "https://tracker.example.test/mcp",
          "credential_ref" => "TRACKER_TOKEN",
          "permission" => "auto",
          "tools" => tracker_tools
        },
        %{
          "name" => "notes",
          "url" => "https://notes.example.test/mcp",
          "credential_mode" => "person",
          "permission" => "auto",
          "tools" => ["read", "write"]
        }
      ]
    }
  end

  defp tool(answer, server, tool),
    do: Enum.find(answer["tools"], &(&1["server"] == server and &1["tool"] == tool))

  defp layer(row, n), do: Enum.find(row["layers"], &(&1["n"] == n))

  describe "admin.session.access" do
    test "names each tool's verdict and the layer that decided it", ctx do
      assert {:ok, answer} =
               API.call("admin.session.access", %{"session_id" => "s-access"}, ctx.root)

      assert answer["session_id"] == "s-access"
      assert answer["agent"] == "build"
      assert answer["own_rules"] == "none_on_platform"

      # Every layer allows the listed tool with no rule on it; the profile's markedBy rule
      # is said beside the verdict, since a call would turn the session sensitive.
      search = tool(answer, "tracker", "search")
      assert search["verdict"] == "allowed"
      assert search["decided_by"] == "every layer allows; marks the session sensitive"
      assert Enum.map(search["layers"], & &1["mark"]) == ~w(ok ok ok ok ok ok ok)
      assert layer(search, 1)["source"] == "toolkit v1"
      assert layer(search, 3)["value"] == "the pod may reach tracker.example.test"
      assert layer(search, 4)["value"] == "as the profile, with the server's own token"
      assert layer(search, 5)["value"] == "build: auto, the server's default"
      assert layer(search, 6)["value"] =~ "nobody's own rules apply"

      # The profile's ask rule decides at the sixth layer.
      get = tool(answer, "tracker", "get")
      assert get["verdict"] == "ask"
      assert get["decided_by"] == "profile rule: ask mcp(tracker.get)"
      assert layer(get, 6) == %{
               "n" => 6,
               "layer" => "rules",
               "mark" => "ask",
               "value" => "dev: ask mcp(tracker.get)",
               "source" => "profile dev"
             }

      # A tool the deny rule names that the toolkit's list leaves out: refused at the
      # second layer, before the rule gets a say.
      delete = tool(answer, "tracker", "delete")
      assert delete["verdict"] == "refused"
      assert delete["decided_by"] == "the toolkit's tool list leaves it out"
      assert layer(delete, 2)["mark"] == "no"
      assert layer(delete, 6)["mark"] == "no"

      # A person-mode server: the owner's identity; refused once the session is sensitive.
      read = tool(answer, "notes", "read")
      assert read["verdict"] == "allowed"
      assert read["decided_by"] == "every layer allows; refused once sensitive"
      assert layer(read, 4)["value"] == "as ada@example.test, with their own connected credential"
      assert layer(read, 7)["value"] == "not sensitive now; refused once it is (mcp(notes))"
      assert answer["sensitive"]["now"] == false
      assert answer["sensitive"]["refused_once"] == ["notes.read", "notes.write"]

      # The built-ins: the tool's default asks at the fifth layer, a deny rule refuses at
      # the sixth, and a reading tool runs.
      shell = tool(answer, "built_in", "shell")
      assert shell["verdict"] == "ask"
      assert shell["decided_by"] == "the agent asks first (build: ask, the tool's default)"
      assert Enum.map(shell["layers"], & &1["mark"]) == ~w(na na na na ask ok ok)

      fetch = tool(answer, "built_in", "web_fetch")
      assert fetch["verdict"] == "refused"
      assert fetch["decided_by"] == "profile rule: dev: deny web_fetch"
      assert tool(answer, "built_in", "read_file")["verdict"] == "allowed"

      # What it was composed from: the toolkit's version and hash, the profile, the time.
      assert answer["read"]["toolkit"]["version"] == 1
      assert answer["read"]["toolkit"]["hash"] == ctx.bundle.hash
      assert answer["read"]["profile"]["name"] == "dev"
      assert {:ok, _at, 0} = DateTime.from_iso8601(answer["read"]["at"])
      assert answer["summary"]["servers"] == 2
      assert answer["summary"]["refused"] == 2
      assert answer["summary"]["ask"] >= 2

      assert Enum.map(answer["servers"], &{&1["server"], &1["offered"], &1["listed"]}) ==
               [{"tracker", true, true}, {"notes", true, true}]

      # Nothing of the session's content.
      refute Map.has_key?(answer, "events")
      refute Map.has_key?(answer, "prompt")
    end

    test "a sensitive session's tools are refused at layer 7 where they were allowed before", ctx do
      {:ok, before} = Admin.session_access(ctx.root, "s-access", "now")
      assert tool(before, "notes", "read")["verdict"] == "allowed"
      assert tool(before, "notes", "write")["verdict"] == "allowed"

      {:ok, _} = Sensitive.mark(ctx.session, ctx.ada)

      {:ok, after_mark} = Admin.session_access(ctx.root, "s-access", "now")
      read = tool(after_mark, "notes", "read")
      assert read["verdict"] == "refused"
      assert read["decided_by"] == "refused since the session turned sensitive"
      assert layer(read, 7)["mark"] == "no"
      assert layer(read, 7)["source"] == "session"
      assert layer(read, 7)["value"] =~ "dev: deny mcp(notes) in a sensitive session"
      assert tool(after_mark, "notes", "write")["verdict"] == "refused"

      # The rest is as it was: the sensitive rule covers notes alone.
      assert tool(after_mark, "tracker", "search")["verdict"] == "allowed"
      assert tool(after_mark, "tracker", "search")["decided_by"] == "every layer allows; marks the session sensitive"
      assert after_mark["sensitive"]["now"] == true
      assert after_mark["sensitive"]["by"] == ctx.ada.subject
      assert after_mark["sensitive"]["refused_once"] == []
    end

    test "a team administrator reads their teams' sessions and is answered not_found for another's", ctx do
      assert {:ok, %{"session_id" => "s-access"}} =
               API.call("admin.session.access", %{"session_id" => "s-access"}, ctx.lead)

      assert {:error, %{message: "not_found", data: %{session_id: "s-access"}}} =
               API.call("admin.session.access", %{"session_id" => "s-access"}, ctx.other_lead)

      assert {:error, %{message: "forbidden"}} =
               Admin.session_access(%{subject: "x", role: :none, teams: []}, "s-access", nil)

      assert {:error, %{message: "not_found"}} = Admin.session_access(ctx.root, "s-none", nil)
    end

    test "last_turn reads the turn's toolkit where the row records one, else now with a reason", ctx do
      {:ok, v2} = Bundles.publish("stable", bundle(["search", "get", "delete"]), announce: false)
      assert v2.version == 2

      # A session pinned to nothing follows the channel: `now` is version 2, where `delete`
      # is listed and the deny rule is what refuses it.
      {:ok, free} =
        Sessions.create(%{id: "s-free", owner_subject: ctx.ada.subject, profile: "dev", team_id: ctx.team.id})

      {:ok, now} = SessionAccess.session(free, "now")
      assert now["as_of"] == "now"
      assert now["read"]["toolkit"]["version"] == 2
      assert tool(now, "tracker", "delete")["decided_by"] == "profile rule: dev: deny mcp(tracker.delete)"

      # No turn recorded: the answer is `now`, and says why.
      {:ok, fallback} = SessionAccess.session(free, "last_turn")
      assert fallback["as_of"] == "now"
      assert fallback["reason"] == "the session has no recorded turn, so this is what it would get now"

      # The per-turn record on the row: the last turn ran on version 1, which is read.
      # The record as the row will carry it once the per-turn field is on the schema, put
      # beside the struct's own fields. A dynamic call on purpose: a struct is closed to the
      # type checker, which warns of the extra key on a plain `Map.put`.
      record = %{version: 1, hash: ctx.bundle.hash, at: ~U[2026-12-12 09:00:00Z]}
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      recorded = apply(Map, :put, [free, :toolkit, record])
      {:ok, last} = SessionAccess.session(recorded, "last_turn")
      assert last["as_of"] == "last_turn"
      assert last["reason"] == nil
      assert last["read"]["toolkit"] == %{"channel" => "stable", "version" => 1, "hash" => ctx.bundle.hash, "at" => "2026-12-12T09:00:00Z"}
      assert tool(last, "tracker", "delete")["decided_by"] == "the toolkit's tool list leaves it out"

      assert {:error, %{message: "invalid_params", data: %{field: "as_of"}}} = SessionAccess.session(free, "yesterday")
    end

    test "a private session has no access the plane can compose", ctx do
      {:ok, _} =
        Sessions.create(%{id: "s-private", owner_subject: ctx.ada.subject, kind: "private"})

      assert {:error, %{message: "invalid_params", data: %{session_id: "s-private", reason: reason}}} =
               Admin.session_access(ctx.root, "s-private", nil)

      assert reason =~ "runs on its owner's computer"
    end
  end

  describe "admin.access.check" do
    setup ctx do
      bob = person("bob@example.test", ["engineering"])

      {:ok, sensitive} =
        Sessions.create(%{
          id: "s-sensitive",
          owner_subject: bob.subject,
          profile: "dev",
          team_id: ctx.team.id,
          bundle_channel: "stable",
          bundle_version: ctx.bundle.version
        })

      {:ok, sensitive} = Sensitive.mark(sensitive, bob)

      {:ok, v2} = Bundles.publish("stable", bundle(["search", "get", "delete"]), announce: false)

      # Behind: pinned to version 1 while version 2 is current; its last turn ran on 1.
      %{bob: bob, sensitive: sensitive, v2: v2}
    end

    test "a matrix of sessions against one server, with the exceptions first", ctx do
      assert {:ok, answer} =
               API.call(
                 "admin.access.check",
                 %{"filter" => %{"profile" => "dev"}, "server" => "notes", "as_of" => "now"},
                 ctx.root
               )

      assert answer["server"] == "notes"
      assert answer["tools"] == ["read", "write"]
      assert answer["tools_listed"] == true
      assert answer["unread"] == []

      rows = Map.new(answer["sessions"], &{&1["session_id"], &1})
      assert rows["s-access"]["verdicts"] == ["allowed", "allowed"]
      assert rows["s-sensitive"]["verdicts"] == ["refused", "refused"]
      assert rows["s-sensitive"]["sensitive"] == true
      assert rows["s-access"]["owner"] == ctx.ada.subject
      # A display name that is the subject again is not shown, so none is decorated here.
      refute Map.has_key?(rows["s-access"], "owner_name")
      assert rows["s-access"]["toolkit"]["standing"] == "behind"
      assert rows["s-access"]["toolkit"]["version"] == 1

      assert answer["answer"] ==
               "2 sessions; of notes's 2 tools, 0 allowed for every session, 0 ask a person first in at least one, 2 refused in at least one"

      kinds = Map.new(answer["exceptions"], &{&1["kind"], &1})
      assert Enum.sort(kinds["behind"]["session_ids"]) == ["s-access", "s-sensitive"]
      assert kinds["behind"]["text"] =~ "would wake on toolkit v1, behind the current v2"
      assert kinds["sensitive"]["session_ids"] == ["s-sensitive"]
      assert kinds["sensitive"]["text"] == "1 session is sensitive; notes's read, write refused for them"
      assert kinds["differs"]["session_ids"] == ["s-sensitive"]
      assert kinds["differs"]["text"] =~ "1 session is answered differently"
      assert kinds["differs"]["text"] =~ "sensitive"

      assert [%{"name" => "dev", "channel" => "stable", "current_version" => 2}] = answer["read"]["profiles"]
    end

    test "the harness's own tools, and a server the toolkit does not carry", ctx do
      assert {:ok, answer} = Admin.access_check(ctx.root, [session_ids: ["s-access"]], "built_in", "now")
      assert "shell" in answer["tools"]
      [row] = answer["sessions"]
      verdicts = Enum.zip(answer["tools"], row["verdicts"]) |> Map.new()
      assert verdicts["shell"] == "ask"
      assert verdicts["web_fetch"] == "refused"
      assert verdicts["read_file"] == "allowed"

      assert {:ok, missing} = Admin.access_check(ctx.root, [session_ids: ["s-access"]], "nowhere", "now")
      assert missing["tools"] == []
      assert missing["answer"] =~ "does not list nowhere's tools"
    end

    test "a team administrator's matrix is their teams' sessions; the filter's words are checked", ctx do
      {:ok, research} =
        Sessions.create(%{
          id: "s-research",
          owner_subject: ctx.bob.subject,
          profile: "dev",
          team_id: Identity.get_team("research").id
        })

      assert {:ok, answer} =
               API.call("admin.access.check", %{"filter" => %{}, "server" => "tracker"}, ctx.lead)

      assert Enum.sort(Enum.map(answer["sessions"], & &1["session_id"])) == ["s-access", "s-sensitive"]
      assert answer["as_of"] == "last_turn"
      assert Enum.all?(answer["sessions"], &(&1["as_of"] == "now" and is_binary(&1["reason"])))

      assert {:ok, theirs} =
               API.call("admin.access.check", %{"filter" => %{"team" => "research"}, "server" => "tracker"}, ctx.root)

      assert Enum.map(theirs["sessions"], & &1["session_id"]) == [research.id]

      assert {:error, %{message: "not_found"}} =
               API.call("admin.access.check", %{"filter" => %{"team" => "research"}, "server" => "tracker"}, ctx.lead)

      assert {:error, %{message: "invalid_params", data: %{field: "state"}}} =
               API.call("admin.access.check", %{"filter" => %{"state" => "some"}, "server" => "tracker"}, ctx.root)

      assert {:error, %{message: "invalid_params", data: %{missing: ["server"]}}} =
               API.call("admin.access.check", %{"filter" => %{}}, ctx.root)
    end
  end
end
