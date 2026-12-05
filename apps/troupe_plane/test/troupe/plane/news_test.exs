defmodule Troupe.Plane.NewsTest do
  @moduledoc """
  Platform news: a platform admin writes a message for everybody in the organisation, with
  a time it shows from and a time it is retired at; each person is shown what shows now
  and puts it away for themselves, on the plane, so it stays away on their other machines.
  """

  use Troupe.Plane.AdminCase, async: false

  alias Troupe.Plane.{Admin, Audit, News, OIDC, Tokens}
  alias Troupe.Plane.News.{Dismissal, Message}
  alias Troupe.Plane.Remote.Watch
  alias Troupe.Protocol.Token

  setup do
    team_with_grant("engineering", "dev", name: "engineering")

    %{
      root: person("root@example.test", ["platform"]),
      ada: person("ada@example.test", ["engineering"]),
      bo: person("bo@example.test", ["engineering"])
    }
  end

  describe "admin.news.put" do
    test "writes a message that shows at once, to everybody, and audits it without its text",
         context do
      assert %{"result" => %{"news" => news, "created" => true}} =
               rpc(context.root, "admin.news.put", %{
                 "attrs" => %{"title" => "  Maintenance on Friday  ", "body" => "From **18:00**."}
               })

      assert %{
               "title" => "Maintenance on Friday",
               "body" => "From **18:00**.",
               "tone" => "info",
               "state" => "showing",
               "retire_at" => nil,
               "created_by" => "root@example.test",
               "dismissed" => 0
             } = news

      for person <- [context.ada, context.bo, context.root] do
        assert %{"result" => %{"news" => [shown], "next_at" => nil}} = rpc(person, "me.news", %{})
        assert shown["id"] == news["id"]
        assert shown["by"] == "root@example.test"
        refute Map.has_key?(shown, "dismissed")
      end

      assert [event] = audited("news.put")
      assert event.subject_id == news["id"]
      assert event.detail["title"] == %{"from" => nil, "to" => "Maintenance on Friday"}
      assert event.detail["body_bytes"] == %{"from" => nil, "to" => 15}
      refute Map.has_key?(event.detail, "body")
      refute inspect(event.detail) =~ "From **"

      # It says what it takes, so a client asks only a plane that has it.
      assert %{"result" => %{"capabilities" => %{"news" => true}}} =
               rpc(context.ada, "initialize", %{"protocol_version" => "1"})
    end

    test "changes only the keys sent, and takes the end away with a null", context do
      later = DateTime.add(DateTime.utc_now(), 3600)

      {:ok, %{"news" => %{"id" => id}}} =
        Admin.news_put(actor(context.root), nil, %{
          "title" => "Moving day",
          "body" => "Bring boxes.",
          "tone" => "important",
          "retire_at" => DateTime.to_iso8601(later)
        })

      assert {:ok, %{"news" => changed, "created" => false, "changes" => changes}} =
               Admin.news_put(actor(context.root), id, %{"title" => "Moving day, again"})

      assert changed["title"] == "Moving day, again"
      assert changed["body"] == "Bring boxes."
      assert changed["tone"] == "important"
      assert changed["retire_at"]
      assert Map.keys(changes) == ["title"]

      assert {:ok, %{"news" => %{"retire_at" => nil, "state" => "showing"}}} =
               Admin.news_put(actor(context.root), id, %{"retire_at" => nil})

      assert Repo.aggregate(Message, :count) == 1
    end

    test "refuses what is not a message, naming the field", context do
      good = %{"title" => "Hello", "body" => "There."}
      past = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -60))

      for {field, value} <- [
            {"title", ""},
            {"title", String.duplicate("a", 121)},
            {"title", "two\nlines"},
            {"body", String.duplicate("a", 4001)},
            {"body", 7},
            {"tone", "urgent"},
            {"show_from", "tomorrow"},
            {"retire_at", past},
            {"team", "engineering"}
          ] do
        assert %{"error" => %{"message" => "invalid_params", "data" => %{"field" => ^field}}} =
                 rpc(context.root, "admin.news.put", %{"attrs" => Map.put(good, field, value)})
      end

      assert %{"error" => %{"message" => "invalid_params", "data" => %{"field" => "title"}}} =
               rpc(context.root, "admin.news.put", %{"attrs" => %{"body" => "No title."}})

      assert %{"error" => %{"message" => "not_found"}} =
               rpc(context.root, "admin.news.put", %{
                 "id" => Ecto.UUID.generate(),
                 "attrs" => %{"title" => "Nobody's"}
               })

      assert Repo.aggregate(Message, :count) == 0
    end

    test "is a platform admin's: a team admin and a member are refused all three", context do
      {:ok, %{"news" => %{"id" => id}}} = Admin.news_put(actor(context.root), nil, %{"title" => "Hello"})

      for {method, params} <- [
            {"admin.news.list", %{}},
            {"admin.news.put", %{"attrs" => %{"title" => "Mine"}}},
            {"admin.news.retire", %{"id" => id}}
          ] do
        assert %{"error" => %{"message" => "forbidden"}} = rpc(context.ada, method, params)
      end

      assert Repo.aggregate(Message, :count) == 1
      assert [%{"state" => "showing"}] = News.list()
    end

    test "is written the same way on a plane whose configuration a repository holds", context do
      Application.put_env(:troupe_plane, :provisioning_mode, :gitops)
      on_exit(fn -> Application.delete_env(:troupe_plane, :provisioning_mode) end)

      assert {:ok, %{"created" => true}} =
               Admin.news_put(actor(context.root), nil, %{"title" => "Still here"})

      assert %{"result" => %{"news" => [%{"title" => "Still here"}]}} =
               rpc(context.ada, "me.news", %{})
    end
  end

  describe "the window" do
    test "a message is scheduled, then showing, then retired, by its two times", context do
      now = DateTime.utc_now()
      soon = DateTime.add(now, 600)
      end_at = DateTime.add(now, 1200)

      {:ok, {message, nil}} =
        News.put("root@example.test", nil, %{
          "title" => "Later",
          "show_from" => DateTime.to_iso8601(soon),
          "retire_at" => DateTime.to_iso8601(end_at)
        })

      assert News.state(message, now) == "scheduled"
      assert News.state(message, soon) == "showing"
      assert News.state(message, end_at) == "retired"

      # Not yet: nobody is shown it, and the answer says when to ask again.
      assert %{"news" => [], "next_at" => next_at} = News.of(context.ada, now)
      assert next_at == message.show_from |> DateTime.to_iso8601()

      # Showing, with the end a client holds it to.
      assert %{"news" => [%{"title" => "Later", "retire_at" => retire_at}], "next_at" => nil} =
               News.of(context.ada, DateTime.add(soon, 1))

      assert retire_at == DateTime.to_iso8601(message.retire_at)

      # Retired: gone, for everybody.
      assert %{"news" => [], "next_at" => nil} = News.of(context.ada, end_at)

      assert [%{"state" => "scheduled"}] = News.list(now)
      assert [%{"state" => "retired"}] = News.list(end_at)
    end

    test "an important message comes before an older one, and the list orders by state",
         context do
      {:ok, _} = Admin.news_put(actor(context.root), nil, %{"title" => "First"})

      {:ok, _} =
        Admin.news_put(actor(context.root), nil, %{"title" => "Urgent", "tone" => "important"})

      {:ok, %{"news" => %{"id" => gone}}} = Admin.news_put(actor(context.root), nil, %{"title" => "Gone"})
      {:ok, _} = Admin.news_retire(actor(context.root), gone)

      {:ok, _} =
        Admin.news_put(actor(context.root), nil, %{
          "title" => "Next week",
          "show_from" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 7 * 86_400))
        })

      assert %{"result" => %{"news" => shown}} = rpc(context.ada, "me.news", %{})
      assert Enum.map(shown, & &1["title"]) == ["Urgent", "First"]

      assert {:ok, %{"news" => listed, "tones" => ["info", "important"]}} =
               Admin.news_list(actor(context.root))

      assert Enum.map(listed, & &1["state"]) == ~w(showing showing scheduled retired)
    end

    test "retiring takes a message from everybody now, once, and is audited", context do
      {:ok, %{"news" => %{"id" => id}}} = Admin.news_put(actor(context.root), nil, %{"title" => "Hello"})

      assert %{"result" => %{"news" => %{"state" => "retired", "retire_at" => at}}} =
               rpc(context.root, "admin.news.retire", %{"id" => id})

      assert %{"result" => %{"news" => []}} = rpc(context.ada, "me.news", %{})

      # Again it is left as it is.
      assert %{"result" => %{"news" => %{"retire_at" => ^at}, "changes" => changes}} =
               rpc(context.root, "admin.news.retire", %{"id" => id})

      assert changes == %{}
      assert [_second, first] = audited("news.retire")
      assert %{"from" => nil, "to" => ^at} = first.detail["retire_at"]

      assert %{"error" => %{"message" => "not_found"}} =
               rpc(context.root, "admin.news.retire", %{"id" => Ecto.UUID.generate()})
    end
  end

  describe "me.news.dismiss" do
    test "puts a message away for the person who did it and nobody else", context do
      {:ok, %{"news" => %{"id" => first}}} = Admin.news_put(actor(context.root), nil, %{"title" => "One"})
      {:ok, %{"news" => %{"id" => second}}} = Admin.news_put(actor(context.root), nil, %{"title" => "Two"})

      assert %{"result" => %{"news" => [%{"id" => ^second}]}} =
               rpc(context.ada, "me.news.dismiss", %{"id" => first})

      # Asked again, as another machine of theirs asks, it is still away.
      assert %{"result" => %{"news" => [%{"id" => ^second}]}} = rpc(context.ada, "me.news", %{})
      assert %{"result" => %{"news" => [_one, _two]}} = rpc(context.bo, "me.news", %{})

      # Said twice it is one row, and an administrator sees how many, not who.
      assert %{"result" => _same} = rpc(context.ada, "me.news.dismiss", %{"id" => first})
      assert Repo.aggregate(Dismissal, :count) == 1

      assert {:ok, %{"news" => listed}} = Admin.news_list(actor(context.root))
      assert %{"dismissed" => 1} = row = Enum.find(listed, &(&1["id"] == first))
      refute inspect(row) =~ "ada@"
    end

    test "refuses a message there is not, or that has not begun to show", context do
      {:ok, %{"news" => %{"id" => later}}} =
        Admin.news_put(actor(context.root), nil, %{
          "title" => "Later",
          "show_from" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 600))
        })

      for id <- [later, Ecto.UUID.generate(), "not-an-id"] do
        assert %{"error" => %{"message" => "not_found"}} =
                 rpc(context.ada, "me.news.dismiss", %{"id" => id})
      end

      assert %{"error" => %{"message" => "invalid_params"}} =
               rpc(context.ada, "me.news.dismiss", %{})

      assert Repo.aggregate(Dismissal, :count) == 0
    end
  end

  describe "a change" do
    test "is told to every watch when a message is written or retired", context do
      :ok = News.subscribe()

      {:ok, %{"news" => %{"id" => id}}} = Admin.news_put(actor(context.root), nil, %{"title" => "Hello"})
      assert_receive {:news_changed, :everyone}

      for person <- [context.ada, context.bo] do
        state = %{user: person}

        assert {:push, {:text, frame}, ^state} = Watch.handle_info({:news_changed, :everyone}, state)

        assert %{"method" => "news.changed", "params" => %{"news" => [%{"id" => ^id}]}} =
                 Jason.decode!(frame)
      end

      {:ok, _} = Admin.news_retire(actor(context.root), id)
      assert_receive {:news_changed, :everyone}

      state = %{user: context.ada}
      assert {:push, {:text, frame}, ^state} = Watch.handle_info({:news_changed, :everyone}, state)
      assert %{"params" => %{"news" => []}} = Jason.decode!(frame)
    end

    test "a dismissal is told to that person's watches, and only theirs", context do
      {:ok, %{"news" => %{"id" => id}}} = Admin.news_put(actor(context.root), nil, %{"title" => "Hello"})
      :ok = News.subscribe()

      {:ok, _} = News.dismiss(context.ada, id)
      assert_receive {:news_changed, "ada@example.test"}

      mine = %{user: context.ada}

      assert {:push, {:text, frame}, ^mine} =
               Watch.handle_info({:news_changed, "ada@example.test"}, mine)

      assert %{"method" => "news.changed", "params" => %{"news" => []}} = Jason.decode!(frame)

      theirs = %{user: context.bo}
      assert {:ok, ^theirs} = Watch.handle_info({:news_changed, "ada@example.test"}, theirs)
    end
  end

  defp actor(user), do: Admin.actor_for(user)

  defp audited(action) do
    Enum.filter(Audit.list(limit: 50), &(&1.action == action))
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
