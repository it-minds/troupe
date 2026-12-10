defmodule Troupe.Plane.FeedbackTest do
  @moduledoc """
  Feedback (#1542): a person sends it from their app, general or about a session they may
  read; the console lists it for their team's administrators and the platform's, who mark
  it read, raise it as an issue they opened themselves, and close it, each audited; the
  person is told when it is raised and when it is closed. The plane sends nothing to
  GitHub.
  """

  use Troupe.Plane.AdminCase, async: false

  import Ecto.Query

  alias Troupe.Plane.{
    Admin,
    Audit,
    FakeWatch,
    Feedback,
    Identity,
    OIDC,
    Sessions,
    Settings,
    Tokens
  }

  alias Troupe.Plane.Feedback.Entry
  alias Troupe.Protocol.Token

  @facts %{
    "client" => "desktop",
    "client_version" => "0.62.0",
    "plane_version" => "0.62.0-beta",
    "profile" => "dev",
    "model" => "claude-sonnet"
  }

  setup do
    engineering = team_with_grant("engineering", "dev", name: "engineering")
    design = team_with_grant("design", "dev", name: "design")
    root = person("root@example.test", ["platform"])
    lead = person("lead@example.test", ["engineering"])
    {:ok, _} = Identity.add_team_admin(engineering, lead.subject, root.subject)
    ada = person("ada@example.test", ["engineering"])
    dee = person("dee@example.test", ["design"])

    {:ok, session} =
      Sessions.create(%{
        id: "s-ada",
        owner_id: ada.id,
        owner_subject: ada.subject,
        profile: "dev",
        team_id: engineering.id
      })

    %{
      root: root,
      lead: lead,
      ada: ada,
      dee: dee,
      session: session,
      engineering: engineering,
      design: design
    }
  end

  describe "me.feedback.send" do
    test "keeps general feedback with the person's words and facts, in their only team",
         context do
      assert %{"result" => %{"feedback" => %{"id" => id, "kind" => "general", "state" => "new"}}} =
               rpc(context.ada, "me.feedback.send", %{
                 "kind" => "general",
                 "text" => "  The palette forgets my last search.  ",
                 "facts" => Map.drop(@facts, ["profile", "model"])
               })

      entry = Repo.get!(Entry, id)
      assert entry.team_id == context.engineering.id
      assert entry.user_id == context.ada.id
      assert entry.subject == "ada@example.test"
      assert entry.text == "The palette forgets my last search."
      assert entry.facts == Map.drop(@facts, ["profile", "model"])
      assert entry.session_id == nil and entry.seq == nil
      assert entry.state == "new" and entry.issue_url == nil and entry.handled_by == nil

      assert %{"result" => %{"capabilities" => %{"feedback" => true}}} =
               rpc(context.ada, "initialize", %{"protocol_version" => "1"})
    end

    test "keeps a session report with the session, the turn and its facts", context do
      assert %{"result" => %{"feedback" => %{"id" => id, "kind" => "session"}}} =
               rpc(context.ada, "me.feedback.send", %{
                 "kind" => "session",
                 "session_id" => "s-ada",
                 "seq" => 42,
                 "text" => "It ran the tests twice.",
                 "facts" => @facts
               })

      assert %Entry{session_id: "s-ada", seq: 42, facts: @facts, team_id: team_id} =
               Repo.get!(Entry, id)

      assert team_id == context.engineering.id
    end

    test "keeps the id and the words alone of a sensitive session", context do
      context.session
      |> Ecto.Changeset.change(sensitive_at: DateTime.utc_now(), sensitive_by: "ada@example.test")
      |> Repo.update!()

      assert %{"result" => %{"feedback" => %{"id" => id}}} =
               rpc(context.ada, "me.feedback.send", %{
                 "kind" => "session",
                 "session_id" => "s-ada",
                 "seq" => 42,
                 "text" => "It read a file it should not have.",
                 "facts" => @facts
               })

      assert %Entry{
               session_id: "s-ada",
               seq: nil,
               facts: facts,
               text: "It read a file it should not have."
             } =
               Repo.get!(Entry, id)

      assert facts == %{}
    end

    test "refuses a session the person may not read, and what is not feedback", context do
      assert %{"error" => %{"message" => "not_found"}} =
               rpc(context.dee, "me.feedback.send", %{
                 "kind" => "session",
                 "session_id" => "s-ada",
                 "text" => "Not mine."
               })

      for {params, field} <- [
            {%{"kind" => "praise", "text" => "Hi"}, "kind"},
            {%{"kind" => "general", "text" => "   "}, "text"},
            {%{"kind" => "general", "text" => String.duplicate("a", 8001)}, "text"},
            {%{"kind" => "general", "text" => "Hi", "facts" => %{"os" => "linux"}}, "facts"},
            {%{"kind" => "general", "text" => "Hi", "facts" => %{"client" => 7}}, "facts"},
            {%{"kind" => "session", "session_id" => "s-ada", "seq" => -1, "text" => "Hi"}, "seq"}
          ] do
        assert %{"error" => %{"message" => "invalid_params", "data" => %{"field" => ^field}}} =
                 rpc(context.ada, "me.feedback.send", params)
      end

      assert %{"error" => %{"message" => "not_found"}} =
               rpc(context.ada, "me.feedback.send", %{
                 "kind" => "general",
                 "text" => "Hi",
                 "team" => "design"
               })

      assert Repo.aggregate(Entry, :count) == 0
    end
  end

  describe "the console's list" do
    test "a team admin sees their team's rows, a platform admin every row, a member none",
         context do
      ours = sent(context.ada, %{"kind" => "general", "text" => "Ours."})
      theirs = sent(context.dee, %{"kind" => "general", "text" => "Theirs."})

      assert {:ok, %{"feedback" => [row]}} =
               Admin.feedback_list(actor(context.lead), nil, nil, nil)

      assert row["id"] == ours
      assert row["team"] == "engineering"
      assert row["person"] == "ada@example.test"
      assert row["text"] == "Ours."

      assert {:error, %{message: "not_found"}} = Admin.feedback_get(actor(context.lead), theirs)

      assert {:error, %{message: "not_found"}} =
               Admin.feedback_mark(actor(context.lead), theirs, "read")

      assert {:ok, %{"feedback" => all}} = Admin.feedback_list(actor(context.root), nil, nil, nil)
      assert Enum.sort(Enum.map(all, & &1["id"])) == Enum.sort([ours, theirs])

      assert {:ok, %{"feedback" => [%{"id" => ^theirs}]}} =
               Admin.feedback_list(actor(context.root), "design", nil, nil)

      assert {:error, %{message: "forbidden"}} =
               Admin.feedback_list(actor(context.ada), nil, nil, nil)
    end

    test "lists new rows first and filters by kind and state", context do
      first = sent(context.ada, %{"kind" => "general", "text" => "First."})

      report =
        sent(context.ada, %{"kind" => "session", "session_id" => "s-ada", "text" => "Second."})

      {:ok, _} = Admin.feedback_mark(actor(context.lead), report, "read")
      third = sent(context.ada, %{"kind" => "general", "text" => "Third."})

      assert {:ok, %{"feedback" => rows}} =
               Admin.feedback_list(actor(context.lead), nil, nil, nil)

      assert Enum.map(rows, & &1["id"]) == [third, first, report]

      assert {:ok, %{"feedback" => [%{"id" => ^report}]}} =
               Admin.feedback_list(actor(context.lead), nil, "session", nil)

      assert {:ok, %{"feedback" => [%{"id" => ^report}]}} =
               Admin.feedback_list(actor(context.lead), nil, nil, "read")

      assert {:error, %{message: "invalid_params"}} =
               Admin.feedback_list(actor(context.lead), nil, nil, "lost")
    end

    test "keeps a row whose session was erased, and says the session is gone", context do
      id = sent(context.ada, %{"kind" => "session", "session_id" => "s-ada", "text" => "Gone."})

      assert {:ok, %{"feedback" => %{"session_erased" => false}}} =
               Admin.feedback_get(actor(context.lead), id)

      {:ok, _} = Sessions.put_state("s-ada", "erased")

      assert {:ok, %{"feedback" => %{"session_id" => "s-ada", "session_erased" => true}}} =
               Admin.feedback_get(actor(context.lead), id)
    end
  end

  describe "working a row" do
    test "read, raised and closed are audited without the words, and the person is told of the last two",
         context do
      FakeWatch.open(context.ada.subject)
      id = sent(context.ada, %{"kind" => "general", "text" => "Secret words."})
      url = "https://github.com/it-minds/troupe/issues/1600"

      assert {:ok, %{"feedback" => %{"state" => "read", "handled_by" => "lead@example.test"}}} =
               Admin.feedback_mark(actor(context.lead), id, "read")

      refute_receive {:told, "ada@example.test", "notifications.event", _told}, 200

      assert {:ok, %{"feedback" => %{"state" => "raised", "issue_url" => ^url}}} =
               rpc_result(context.lead, "admin.feedback.raised", %{"id" => id, "issue_url" => url})

      assert_receive {:told, "ada@example.test", "notifications.event", raised}, 5_000

      assert %{
               "event" => "feedback",
               "state" => "raised",
               "link" => ^url,
               "team" => "engineering"
             } = raised

      assert raised["id"] == "feedback:#{id}:raised"

      assert {:ok, %{"feedback" => %{"state" => "closed"}}} =
               Admin.feedback_mark(actor(context.lead), id, "closed")

      assert_receive {:told, "ada@example.test", "notifications.event", closed}, 5_000
      assert %{"event" => "feedback", "state" => "closed", "link" => nil} = closed

      for action <- ~w(feedback.read feedback.raised feedback.closed) do
        assert [event] = audited(action)
        assert event.subject_id == id
        assert event.actor == "lead@example.test"
        refute inspect(event.detail) =~ "Secret words"
      end

      assert [raised_event] = audited("feedback.raised")
      assert raised_event.detail["issue_url"] == %{"from" => nil, "to" => url}

      # Again, it is left as it is and nothing more is audited.
      assert {:ok, %{"changes" => changes}} =
               Admin.feedback_mark(actor(context.lead), id, "closed")

      assert changes == %{}
      assert length(audited("feedback.closed")) == 1
    end

    test "takes only a GitHub issue's address, and no state but read and closed", context do
      id = sent(context.ada, %{"kind" => "general", "text" => "Hi."})

      for url <- [
            "http://github.com/it-minds/troupe/issues/1",
            "https://github.example/it-minds/troupe/issues/1",
            "https://github.com/it-minds/troupe/pull/1",
            "https://github.com/it-minds/troupe/issues/one",
            "https://github.com/it-minds/troupe/issues/1?x=1",
            "https://github.com//troupe/issues/1",
            7
          ] do
        assert {:error, %{message: "invalid_params"}} =
                 Admin.feedback_raised(actor(context.lead), id, url)
      end

      assert {:error, %{message: "invalid_params"}} =
               Admin.feedback_mark(actor(context.lead), id, "raised")

      assert {:error, %{message: "invalid_params"}} =
               Admin.feedback_mark(actor(context.lead), id, "new")

      assert Repo.get!(Entry, id).state == "new"
    end
  end

  describe "retention" do
    test "nothing goes while feedback_keep_days is 0; past it, the old rows go", context do
      old = sent(context.ada, %{"kind" => "general", "text" => "Old."})
      fresh = sent(context.ada, %{"kind" => "general", "text" => "Fresh."})

      Repo.update_all(from(f in Entry, where: f.id == ^old),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -40 * 86_400)]
      )

      assert Feedback.sweep() == 0

      {:ok, _} = Settings.put("feedback_keep_days", "30", "root@example.test")
      assert Feedback.sweep() == 1
      assert Repo.get(Entry, old) == nil
      assert Repo.get(Entry, fresh)
    end
  end

  defp sent(user, params) do
    assert {:ok, %{"feedback" => %{"id" => id}}} = Feedback.submit(user, params)
    id
  end

  defp actor(user), do: Admin.actor_for(user)

  defp audited(action) do
    Enum.filter(Audit.list(limit: 50), &(&1.action == action))
  end

  defp rpc_result(user, method, params) do
    case rpc(user, method, params) do
      %{"result" => result} -> {:ok, result}
      %{"error" => error} -> {:error, error}
    end
  end

  defp rpc(user, method, params) do
    {:ok, token, _payload} =
      Tokens.mint(
        %{
          "sub" => user.subject,
          "name" => user.display_name,
          "scopes" => Enum.map(Token.scopes_for("owner"), &Atom.to_string/1)
        },
        audience: OIDC.audience()
      )

    build_conn()
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
    |> post(
      "/rpc",
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    )
    |> Map.fetch!(:resp_body)
    |> Jason.decode!()
  end
end
