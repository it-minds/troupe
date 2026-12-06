defmodule Troupe.Plane.NotificationWebhooksTest do
  @moduledoc """
  A webhook channel (#1346): an administrator's instance posts a person's notifications to
  a URL, in a preset's or a template's shape, signed with Standard Webhooks headers under a
  key in OpenBao transit; a team's instance is told its sessions' events, for the people
  who chose it; a URL that answers 410 to every attempt marks it gone, and a new one clears
  it. A person's own (#1347): at most three, told their events alone, read by nobody else.
  All of it only while the administrator has `chat_channels` on (#1455); off, none of it is
  offered and nothing is posted, and the channels and choices are kept for when it is on.

  Against the development OpenBao's transit engine, which holds each instance's key, and a
  receiver on one of this machine's own addresses that the URL checks allow.
  """

  use Troupe.Plane.DataCase, async: false

  import Phoenix.ConnTest

  alias Troupe.Plane.{Admin, Audit, OIDC, Sessions, Settings, Tokens, TransitHmac}
  alias Troupe.Plane.Notifications

  alias Troupe.Plane.Notifications.{
    Deliveries,
    Delivery,
    Events,
    Instance,
    Instances,
    Preference,
    Template
  }

  alias Troupe.Plane.Triggers.Notify
  alias Troupe.Protocol.Token

  @endpoint Troupe.Plane.Web.Endpoint
  @moduletag timeout: 120_000

  defmodule Receiver do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(test), do: test

    # Answers each post with the next status the test queued, 200 once none is left.
    @impl Plug
    def call(conn, test) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      headers = Map.new(conn.req_headers)
      send(test, {:posted, conn.request_path, headers, body, System.monotonic_time(:millisecond)})

      {status, extra} =
        Agent.get_and_update(__MODULE__, fn
          [next | rest] -> {next, rest}
          [] -> {{200, []}, []}
        end)

      conn
      |> then(
        &Enum.reduce(extra, &1, fn {k, v}, conn -> Plug.Conn.put_resp_header(conn, k, v) end)
      )
      |> Plug.Conn.send_resp(status, "")
    end
  end

  setup do
    unless bao_reachable?(), do: flunk("no OpenBao; bring it up with `scripts/dev-up`")

    Application.put_env(:troupe_plane, :egress_allowed, fn _host -> true end)
    on_exit(fn -> Application.delete_env(:troupe_plane, :egress_allowed) end)

    # On, as an administrator turns it; the tests of it off turn it off again.
    {:ok, _} = Settings.put("chat_channels", "true", "root@example.test")

    start_supervised!(%{
      id: Receiver,
      start: {Agent, :start_link, [fn -> [] end, [name: Receiver]]}
    })

    address = own_address()

    {:ok, listener} =
      start_supervised(
        {Bandit,
         plug: {Receiver, self()}, scheme: :http, ip: address, port: 0, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(listener)

    engineering = team_with_grant("engineering", "dev", name: "engineering")
    _docs = team_with_grant("docs", "dev", name: "docs")
    bo = person("bo@example.test", ["engineering"])
    di = person("di@example.test", ["docs"])

    {:ok, _} =
      Sessions.create(%{
        id: "s-bo",
        owner_subject: bo.subject,
        profile: "dev",
        team_id: engineering.id
      })

    Repo.update_all(from(s in Troupe.Plane.Sessions.Session, where: s.id == "s-bo"),
      set: [title: "Fix the \"login\" page"]
    )

    {:ok, _} =
      Sessions.create(%{id: "s-di", owner_subject: di.subject, profile: "dev", team_id: nil})

    %{
      url: "http://#{:inet.ntoa(address)}:#{port}",
      bo: bo,
      di: di,
      root: %{subject: "root@example.test", role: :platform_admin, teams: []},
      lead: %{subject: "lead@example.test", role: :team_admin, teams: ["engineering"]}
    }
  end

  describe "a template" do
    test "is refused a placeholder outside a string, naming it and its line" do
      assert {:error, reason} = Template.check(~s({\n  "text": "{{title}}",\n  "n": {{event}}\n}))
      assert reason =~ "{{event}} on line 3 stands outside a JSON string"
    end

    test "is refused a placeholder that is not one, naming it" do
      assert {:error, reason} = Template.check(~s({"text": "{{title}} {{secret}}"}))
      assert reason =~ "{{secret}} on line 1 is not a placeholder"
      assert reason =~ "{{session_title}}"
    end

    test "is refused one in a key, anything that is not JSON, and anything but an object" do
      assert {:error, reason} = Template.check(~s({"{{team}}": "x"}))
      assert reason =~ "holds a placeholder; one stands in a value, not a key"
      assert {:error, reason} = Template.check(~s({"text": "x",\n}))
      assert reason =~ "stops being JSON on line"
      assert {:error, reason} = Template.check(~s(["{{title}}"]))
      assert reason =~ "a JSON object"
    end

    test "fills each value JSON-escaped, so none can end its string or add a field" do
      values = %{"title" => ~s(a "quoted" title\n", "admin": true, "x": "), "team" => nil}
      {:ok, body} = Template.render(~s({"text": "*{{title}}* {{team}}"}), values)

      assert Jason.decode!(body) == %{
               "text" => ~s(*a "quoted" title\n", "admin": true, "x": "* )
             }
    end
  end

  describe "the presets" do
    test "each says the vendor format it follows, as of a date, and passes the rule" do
      for preset <- Template.presets() do
        assert preset["as_of"] =~ ~r/^\d{4}-\d{2}-\d{2}$/
        assert String.starts_with?(preset["documentation"], "https://")
        assert Template.check(preset["template"]) == :ok, preset["name"]
      end

      assert Enum.map(Template.presets(), & &1["name"]) == ~w(troupe slack teams rocketchat)
    end

    test "teams is a Workflows message whose one attachment is an Adaptive Card" do
      body = filled("teams")

      assert %{"type" => "message", "attachments" => [attachment]} = body
      assert attachment["contentType"] == "application/vnd.microsoft.card.adaptive"
      card = attachment["content"]
      assert card["type"] == "AdaptiveCard"
      assert card["version"] == "1.4"
      assert card["$schema"] == "http://adaptivecards.io/schemas/adaptive-card.json"
      assert Enum.all?(card["body"], &(&1["type"] in ~w(TextBlock FactSet)))
      assert [%{"type" => "Action.OpenUrl", "url" => "/app#/session/s-sample"}] = card["actions"]
    end

    test "teams mentions a person who has a handle, by the card's msteams.entities, and names nobody who has none" do
      values = Template.sample("engineering", "Ada Lovelace", "ada@example.test")

      card = fn handle ->
        {:ok, body} = Template.render(Template.preset_text("teams", handle), values)
        hd(Jason.decode!(body)["attachments"])["content"]
      end

      mentioned = card.("ada@example.test")
      assert Template.check(Template.preset_text("teams", "ada@example.test")) == :ok
      assert mentioned["version"] == "1.4"

      assert mentioned["msteams"] == %{
               "entities" => [
                 %{
                   "type" => "mention",
                   "text" => "<at>Ada Lovelace</at>",
                   "mentioned" => %{"id" => "ada@example.test", "name" => "Ada Lovelace"}
                 }
               ]
             }

      assert Enum.any?(mentioned["body"], &(&1["text"] =~ "<at>Ada Lovelace</at>"))

      for none <- [nil, ""] do
        plain = card.(none)
        refute Map.has_key?(plain, "msteams")
        refute inspect(plain) =~ "<at>"
        assert plain["body"] |> Enum.map(& &1["type"]) == ~w(TextBlock TextBlock FactSet)
      end
    end

    test "slack is text and blocks of sections and contexts in mrkdwn" do
      body = filled("slack")

      assert is_binary(body["text"]) and body["text"] != ""
      assert [%{"type" => "section", "text" => %{"type" => "mrkdwn"}}, context] = body["blocks"]
      assert %{"type" => "context", "elements" => [%{"type" => "mrkdwn"}]} = context
      assert Map.keys(body) -- ~w(text blocks) == []
    end

    test "rocketchat is text and attachments with a title link and short fields" do
      body = filled("rocketchat")

      assert is_binary(body["text"])

      assert [%{"title_link" => "/app#/session/s-sample", "fields" => fields}] =
               body["attachments"]

      assert Enum.all?(fields, &match?(%{"short" => true, "title" => _, "value" => _}, &1))
    end

    test "each names the escape its text needs, and a title with & < > is filled by it" do
      assert Template.escape("slack") == "slack-mrkdwn"
      assert Template.escape("rocketchat") == "rocketchat-markdown"
      assert Template.escape("teams") == nil
      assert Template.escape("troupe") == nil

      title = "<fix> & <test> *bold* [x](y)"
      handle = "<@U123>"
      link = "https://example.test/app?a=1&b=2"

      values =
        Map.merge(Template.sample("engineering", "Sam", handle), %{
          "session_title" => title,
          "link" => link
        })

      fill = fn preset ->
        {:ok, body} =
          Template.render(Template.preset_text(preset), values, Template.escape(preset))

        body
      end

      slack = fill.("slack")
      assert slack =~ "&lt;fix&gt; &amp; &lt;test&gt;"
      refute slack =~ "<fix>"
      assert slack =~ "<@U123>"
      assert slack =~ link

      rocket = Jason.decode!(fill.("rocketchat"))
      assert hd(rocket["attachments"])["text"] =~ ~S|<fix\> & <test\> \*bold\* \[x\](y)|
      assert hd(rocket["attachments"])["title_link"] == link
      assert rocket["text"] =~ handle

      for plain <- ~w(troupe teams) do
        assert fill.(plain) =~ "<fix> & <test>"
      end
    end

    test "troupe carries every placeholder under its own name" do
      assert Map.keys(filled("troupe")) |> Enum.sort() == Enum.sort(Template.placeholders())
    end
  end

  describe "an administrator" do
    test "makes one with its key answered once, and a listing says only the URL's host",
         context do
      assert {:ok, %{"channel" => channel, "secret" => "whsec_" <> _, "created" => true}} =
               keep(context.root, %{
                 "name" => "everyone",
                 "url" => context.url <> "/hook?token=sekrit"
               })

      assert channel["scope"] == "organisation"
      assert channel["preset"] == "troupe"
      assert channel["default_on"] == false
      assert channel["key"]["version"] == 1

      {:ok, %{"channels" => [listed]}} = Admin.notification_channels_list(context.root)
      refute inspect(listed) =~ "sekrit"
      assert listed["host"] == URI.parse(context.url).host

      refute Enum.any?(Audit.list(), &(inspect(&1.detail) =~ "sekrit"))
    end

    test "is refused a template that breaks the rule, with the line that says which", context do
      assert {:error, %{data: %{field: "template", reason: reason}}} =
               keep(context.root, %{
                 "name" => "relay",
                 "url" => context.url,
                 "template" => ~s({"text": "{{who}}"})
               })

      assert reason =~ "{{who}} on line 1 is not a placeholder"
      assert Instances.get("relay") == nil
    end

    test "of a team makes its instances and not the organisation's, and sees no other's",
         context do
      assert {:error, %{message: "forbidden"}} =
               keep(context.lead, %{
                 "name" => "everyone",
                 "url" => context.url
               })

      assert {:error, %{message: "not_found"}} =
               keep(context.lead, %{
                 "name" => "docs-chat",
                 "url" => context.url,
                 "team" => "docs"
               })

      assert {:ok, _} =
               keep(context.lead, %{
                 "name" => "eng-teams",
                 "url" => context.url,
                 "team" => "engineering",
                 "preset" => "teams"
               })

      {:ok, _} =
        keep(context.root, %{"name" => "everyone", "url" => context.url})

      {:ok, %{"channels" => listed}} = Admin.notification_channels_list(context.lead)
      assert Enum.map(listed, & &1["name"]) == ["eng-teams"]

      assert {:error, %{message: "not_found"}} =
               Admin.notification_channel_delete(context.lead, "everyone")
    end

    test "previews a preset and sends a test, signed, naming themselves", context do
      {:ok, %{"preview" => preview}} = Admin.notification_channel_test(context.root, nil, "slack")
      assert %{"blocks" => _} = Jason.decode!(preview)

      {:ok, %{"secret" => secret}} =
        keep(context.root, %{
          "name" => "relay",
          "url" => context.url <> "/r"
        })

      assert {:ok, %{"delivered" => true, "preview" => sent}} =
               Admin.notification_channel_test(context.root, "relay")

      assert_receive {:posted, "/r", headers, ^sent, _at}, 5_000
      assert signed?(secret, headers, sent)
      assert Jason.decode!(sent)["event"] == "waiting"
    end

    test "removing a team removes its channels, their keys and their choices, and says so in the audit",
         context do
      assert {:ok, %{"channel" => %{"name" => "docs-chat"}}} =
               keep(context.root, %{
                 "name" => "docs-chat",
                 "url" => context.url <> "/docs",
                 "team" => "docs"
               })

      assert {:ok, %{"channel" => %{"name" => "everyone"}}} =
               keep(context.root, %{"name" => "everyone", "url" => context.url <> "/all"})

      %Instance{} = docs = Instances.get("docs-chat")
      kept = Instances.get("everyone")
      key = Instances.transit_name(docs)
      assert {:ok, _} = TransitHmac.hmac(key, "probe")

      rpc(context.di, "me.notifications.set", %{
        "event" => "waiting",
        "instance" => "docs-chat",
        "enabled" => true
      })

      assert {:ok, _} = Admin.team_disable(context.root, "docs")

      assert Instances.get("docs-chat") == nil
      assert {:error, _} = TransitHmac.hmac(key, "probe")
      refute Repo.exists?(from(p in Preference, where: p.instance == "docs-chat"))

      # An organisation's channel is no team's and stays, with its key.
      assert %Instance{} = Instances.get("everyone")
      assert {:ok, _} = TransitHmac.hmac(Instances.transit_name(kept), "probe")

      assert Enum.any?(Audit.list(), fn entry ->
               entry.action == "notification.channel.delete" and entry.subject_id == "docs-chat" and
                 entry.detail["reason"] == "team removed"
             end)
    end

    test "deletes one, with everybody's choices and handles for it and its key", context do
      {:ok, _} =
        keep(context.root, %{"name" => "everyone", "url" => context.url})

      instance = Instances.get("everyone")

      rpc(context.bo, "me.notifications.set", %{
        "event" => "waiting",
        "instance" => "everyone",
        "enabled" => true
      })

      rpc(context.bo, "me.notifications.handle.set", %{
        "instance" => "everyone",
        "handle" => "@bo"
      })

      assert {:ok, %{"deleted" => true}} =
               Admin.notification_channel_delete(context.root, "everyone")

      assert Repo.all(Troupe.Plane.Notifications.Preference) == []
      assert Repo.all(Troupe.Plane.Notifications.Handle) == []
      assert {:error, _} = TransitHmac.hmac(Instances.transit_name(instance), "x")
    end
  end

  describe "a delivery" do
    test "reaches the person who chose a team's instance, in its shape, naming them by handle",
         context do
      {:ok, %{"secret" => secret}} =
        keep(context.root, %{
          "name" => "eng-teams",
          "url" => context.url <> "/teams",
          "team" => "engineering",
          "preset" => "teams"
        })

      # Opt-in: nobody who chose nothing is told on it.
      assert :ok = Events.session(report("s-bo", "waiting", "call:c-0", "question"))
      refute_receive {:posted, "/teams", _, _, _}, 500

      assert %{"result" => %{"webhooks" => [%{"name" => "eng-teams", "scope" => "team"}]}} =
               rpc(context.bo, "me.notifications.set", %{
                 "event" => "waiting",
                 "instance" => "eng-teams",
                 "enabled" => true
               })

      rpc(context.bo, "me.notifications.handle.set", %{
        "instance" => "eng-teams",
        "handle" => "bo@example.test"
      })

      assert :ok = Events.session(report("s-bo", "waiting", "call:c-1", "question"))
      assert_receive {:posted, "/teams", headers, body, _at}, 5_000

      assert signed?(secret, headers, body)
      card = hd(Jason.decode!(body)["attachments"])["content"]
      text = inspect(card)
      assert text =~ "Waiting for you"
      assert text =~ "waiting for an answer"
      assert text =~ "bo@example.test"

      assert [%{"type" => "mention", "text" => at, "mentioned" => %{"id" => "bo@example.test"}}] =
               card["msteams"]["entities"]

      assert at =~ ~r/^<at>.+<\/at>$/
      assert Enum.any?(card["body"], &(&1["text"] =~ at))
      assert text =~ ~s(Fix the \\"login\\" page)
      assert [%{"url" => "/app#/session/s-bo"}] = card["actions"]

      assert eventually(fn ->
               match?(
                 [%Delivery{instance: "eng-teams", state: "delivered"}],
                 webhook_deliveries()
               )
             end)
    end

    test "of another team's session is not told on a team's instance", context do
      {:ok, _} =
        keep(context.root, %{
          "name" => "eng-teams",
          "url" => context.url,
          "team" => "engineering",
          "default_on" => true
        })

      assert :ok = Events.session(report("s-di", "waiting", "call:c-1", "approval"))
      refute_receive {:posted, _, _, _, _}, 500
      assert webhook_deliveries() == []
    end

    test "is told everybody on an organisation's instance its administrator made on", context do
      {:ok, _} =
        keep(context.root, %{
          "name" => "everyone",
          "url" => context.url <> "/all",
          "default_on" => true
        })

      assert :ok = Events.session(report("s-di", "turn_ended", "seq:1", nil))
      assert_receive {:posted, "/all", _headers, body, _at}, 5_000

      assert %{"event" => "turn_ended", "person" => "di@example.test", "handle" => ""} =
               Jason.decode!(body)
    end

    test "is retried on a 5xx and after what a 429 asks, the same webhook-id each time",
         context do
      {:ok, _} =
        keep(context.root, %{
          "name" => "everyone",
          "url" => context.url,
          "default_on" => true
        })

      Agent.update(Receiver, fn _ -> [{503, []}, {429, [{"retry-after", "1"}]}] end)
      assert :ok = Events.session(report("s-bo", "waiting", "call:c-1", "approval"))

      assert_receive {:posted, _, %{"webhook-id" => id}, _, _}, 5_000
      assert_receive {:posted, _, %{"webhook-id" => ^id}, _, asked}, 5_000
      assert_receive {:posted, _, %{"webhook-id" => ^id}, _, again}, 5_000
      assert again - asked >= 1_000

      assert eventually(fn ->
               match?([%Delivery{state: "delivered", attempts: 3}], webhook_deliveries())
             end)
    end

    test "answered 410 every time marks the instance gone, and a new URL clears it", context do
      {:ok, _} =
        keep(context.root, %{
          "name" => "everyone",
          "url" => context.url,
          "default_on" => true
        })

      Agent.update(Receiver, fn _ -> [{410, []}, {410, []}, {410, []}] end)
      assert :ok = Events.session(report("s-bo", "waiting", "call:c-1", "approval"))

      assert eventually(fn ->
               match?([%Delivery{state: "gone", attempts: 3}], webhook_deliveries())
             end)

      assert %Instance{state: "gone", gone_reason: reason} = Instances.get("everyone")
      assert reason =~ "answered 410"

      {:ok, %{"channels" => [%{"state" => "gone"}]}} =
        Admin.notification_channels_list(context.root)

      for _attempt <- 1..3, do: assert_receive({:posted, _, _, _, _}, 5_000)

      # Nothing more is tried on it.
      assert :ok = Events.session(report("s-bo", "waiting", "call:c-2", "approval"))
      refute_receive {:posted, _, _, _, _}, 500

      {:ok, %{"channel" => %{"state" => "ok"}}} =
        keep(context.root, %{
          "name" => "everyone",
          "url" => context.url <> "/new"
        })

      assert :ok = Events.session(report("s-bo", "waiting", "call:c-3", "approval"))
      assert_receive {:posted, "/new", _, _, _}, 5_000
    end
  end

  describe "a person's own webhook" do
    test "is made with its key answered once, told its owner's events alone once chosen",
         context do
      assert %{"result" => %{"secret" => "whsec_" <> _ = secret} = made} =
               own(context.bo, %{
                 "name" => "dm",
                 "url" => context.url <> "/dm",
                 "preset" => "slack"
               })

      assert %{"created" => true, "channel" => "dm." <> _ = name, "own_most" => 3} = made

      assert [%{"scope" => "person", "label" => "dm", "preset" => "slack", "team" => nil} = row] =
               made["webhooks"]

      assert row["host"] == URI.parse(context.url).host
      refute Map.has_key?(row, "url")

      # The key is the caller's alone: the answer the person's other clients hear has none.
      refute inspect(Notifications.of(context.bo)) =~ secret

      # Opt-in, as an administrator's is.
      assert :ok = Events.session(report("s-bo", "waiting", "call:c-0", "question"))
      refute_receive {:posted, "/dm", _, _, _}, 500

      assert %{"result" => %{"events" => [%{"channels" => %{^name => true}} | _]}} =
               rpc(context.bo, "me.notifications.set", %{
                 "event" => "waiting",
                 "instance" => name,
                 "enabled" => true
               })

      assert :ok = Events.session(report("s-bo", "waiting", "call:c-1", "question"))
      assert_receive {:posted, "/dm", headers, body, _at}, 5_000
      assert signed?(secret, headers, body)
      assert inspect(Jason.decode!(body)) =~ "Waiting for you"

      # Another person's session is never told on it, whatever they chose.
      assert :ok = Events.session(report("s-di", "waiting", "call:c-2", "question"))
      refute_receive {:posted, "/dm", _, _, _}, 500

      assert eventually(fn ->
               match?([%Delivery{instance: ^name, state: "delivered"}], webhook_deliveries())
             end)

      assert {:ok, %{"deliveries" => [%{"instance" => ^name, "state" => "delivered"} | _]}} =
               Deliveries.of(context.bo)
    end

    test "is nobody else's: not listed, chosen, tested or removed by another, an administrator included",
         context do
      %{"result" => %{"channel" => name}} =
        own(context.bo, %{"name" => "dm", "url" => context.url, "preset" => "slack"})

      assert %{"result" => %{"webhooks" => [], "instances" => ["app", "push"]}} =
               rpc(context.di, "me.notifications", %{})

      assert %{"error" => %{"data" => %{"field" => "instance"}}} =
               rpc(context.di, "me.notifications.set", %{
                 "event" => "waiting",
                 "instance" => name,
                 "enabled" => true
               })

      assert %{"error" => %{"data" => %{"channel" => "dm"}}} =
               rpc(context.di, "me.notifications.channel.delete", %{"name" => "dm"})

      assert %{"error" => %{"data" => %{"channel" => ^name}}} =
               rpc(context.di, "me.notifications.channel.test", %{"name" => name})

      # The administrator's listing holds none, and naming it finds nothing.
      assert {:ok, %{"channels" => []}} = Admin.notification_channels_list(context.root)

      assert {:error, %{data: %{channel: ^name}}} =
               Admin.notification_channel_delete(context.root, name)

      assert {:error, %{data: %{channel: ^name}}} =
               Admin.notification_channel_put(context.root, %{
                 "name" => name,
                 "url" => context.url
               })
    end

    test "is at most three, the fourth refused with the limit; a name already theirs is changed",
         context do
      for label <- ~w(one two three) do
        assert %{"result" => %{"created" => true}} =
                 own(context.bo, %{"name" => label, "url" => context.url})
      end

      assert %{"error" => %{"data" => %{"field" => "channel", "reason" => reason}}} =
               own(context.bo, %{"name" => "four", "url" => context.url})

      assert reason =~ "you have 3 webhooks of your own, the most a person may have"

      # The same name again is the one they have, changed, and no fourth.
      assert %{"result" => %{"created" => false, "webhooks" => rows}} =
               own(context.bo, %{
                 "name" => "two",
                 "url" => context.url <> "/two",
                 "default_on" => true
               })

      assert [%{"default_on" => true}] = Enum.filter(rows, &(&1["label"] == "two"))
      assert length(Instances.own(context.bo)) == 3

      # Somebody else has three of their own.
      assert %{"result" => %{"created" => true}} =
               own(context.di, %{"name" => "one", "url" => context.url})
    end

    test "is held to the template rule and has no team, a key only when it is made", context do
      assert %{"error" => %{"data" => %{"field" => "template", "reason" => reason}}} =
               own(context.bo, %{
                 "name" => "dm",
                 "url" => context.url,
                 "template" => ~s({"text": "{{title}} {{session_text}}"})
               })

      assert reason =~ "{{session_text}} on line 1 is not a placeholder"

      assert %{"error" => %{"data" => %{"field" => "team"}}} =
               own(context.bo, %{"name" => "dm", "url" => context.url, "team" => "engineering"})

      assert %{"error" => %{"data" => %{"field" => "url"}}} =
               own(context.bo, %{"name" => "dm", "url" => "http://127.0.0.1/hook"})

      assert %{"result" => %{"created" => true}} =
               own(context.bo, %{"name" => "dm", "url" => context.url})

      assert %{"error" => %{"data" => %{"field" => "secret"}}} =
               own(context.bo, %{
                 "name" => "dm",
                 "secret" => "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))
               })

      assert %{"result" => %{"preview" => preview, "delivered" => false}} =
               rpc(context.bo, "me.notifications.channel.test", %{"preset" => "rocketchat"})

      assert preview =~ "bo@example.test"
    end

    test "is tested by its name and removed with every choice and its key", context do
      %{"result" => %{"channel" => name}} =
        own(context.bo, %{"name" => "dm", "url" => context.url <> "/dm", "preset" => "slack"})

      rpc(context.bo, "me.notifications.set", %{
        "event" => "waiting",
        "instance" => name,
        "enabled" => true
      })

      assert %{"result" => %{"delivered" => true}} =
               rpc(context.bo, "me.notifications.channel.test", %{"name" => "dm"})

      assert_receive {:posted, "/dm", _, _, _}, 5_000
      instance = Instances.get(name)
      assert {:ok, _} = TransitHmac.hmac(Instances.transit_name(instance), "x")

      assert %{"result" => %{"webhooks" => [], "instances" => ["app", "push"]}} =
               rpc(context.bo, "me.notifications.channel.delete", %{"name" => "dm"})

      assert Repo.all(from(p in Preference, where: p.instance == ^name)) == []
      assert {:error, _} = TransitHmac.hmac(Instances.transit_name(instance), "x")
    end
  end

  describe "a person" do
    test "sees the instances they may choose, and sends themselves a test with their handle",
         context do
      {:ok, _} =
        keep(context.root, %{
          "name" => "eng-slack",
          "url" => context.url,
          "team" => "engineering",
          "preset" => "slack"
        })

      assert %{"result" => %{"webhooks" => [], "instances" => ["app", "push"]}} =
               rpc(context.di, "me.notifications", %{})

      assert %{"result" => %{"instances" => ["app", "push", "eng-slack"], "events" => events}} =
               rpc(context.bo, "me.notifications", %{})

      assert Enum.all?(events, &(&1["channels"]["eng-slack"] == false))

      rpc(context.bo, "me.notifications.handle.set", %{
        "instance" => "eng-slack",
        "handle" => "<@U0BO>"
      })

      assert %{"result" => %{"delivered" => true}} =
               rpc(context.bo, "me.notifications.test", %{"instance" => "eng-slack"})

      assert_receive {:posted, _, _, body, _}, 5_000
      assert inspect(Jason.decode!(body)) =~ "<@U0BO>"

      # Another team's is nobody else's to choose or test.
      assert %{"error" => %{"data" => %{"field" => "instance"}}} =
               rpc(context.di, "me.notifications.test", %{"instance" => "eng-slack"})
    end
  end

  describe "with chat channels off" do
    setup context do
      {:ok, _} =
        keep(context.root, %{
          "name" => "eng-teams",
          "url" => context.url <> "/teams",
          "team" => "engineering",
          "preset" => "teams"
        })

      # Bo chose it and named his handle while it was on.
      rpc(context.bo, "me.notifications.set", %{
        "event" => "waiting",
        "instance" => "eng-teams",
        "enabled" => true
      })

      rpc(context.bo, "me.notifications.handle.set", %{
        "instance" => "eng-teams",
        "handle" => "bo@example.test"
      })

      {:ok, _} = Settings.put("chat_channels", "false", "root@example.test")
      :ok
    end

    test "the plane says neither capability and lists no webhooks", context do
      assert %{"result" => %{"capabilities" => capabilities}} =
               rpc(context.bo, "initialize", %{})

      assert capabilities["notifications"] == true
      refute Map.has_key?(capabilities, "notification_webhooks")
      refute Map.has_key?(capabilities, "notification_own_webhooks")

      assert %{"result" => answer} = rpc(context.bo, "me.notifications", %{})
      assert answer["instances"] == ["app", "push"]
      refute Map.has_key?(answer, "webhooks")
      refute Map.has_key?(answer, "own_most")
      assert Enum.all?(answer["events"], &(Map.keys(&1["channels"]) == ["app", "push"]))
    end

    test "a person's chat methods answer as a plane without them", context do
      for {method, params} <- [
            {"me.notifications.channel.put",
             %{"channel" => %{"name" => "slack-dm", "url" => context.url, "preset" => "slack"}}},
            {"me.notifications.channel.delete", %{"name" => "slack-dm"}},
            {"me.notifications.channel.test", %{"preset" => "slack"}},
            {"me.notifications.handle.set", %{"instance" => "eng-teams", "handle" => "bo"}},
            {"me.notifications.test", %{"instance" => "eng-teams"}}
          ] do
        assert %{"error" => %{"code" => -32_601, "data" => %{"method" => ^method}}} =
                 rpc(context.bo, method, params)
      end

      refute_receive {:posted, _, _, _, _}, 200
      assert Repo.aggregate(from(i in Instance, where: not is_nil(i.user_id)), :count) == 0
    end

    test "nothing is posted or recorded on a webhook, and turning it on brings the choice back",
         context do
      assert :ok = Events.session(report("s-bo", "waiting", "call:c-1", "question"))
      refute_receive {:posted, "/teams", _, _, _}, 500
      assert webhook_deliveries() == []

      {:ok, _} = Settings.put("chat_channels", "true", "root@example.test")

      assert %{"result" => %{"webhooks" => [%{"name" => "eng-teams", "handle" => "bo@example.test"}]} = answer} =
               rpc(context.bo, "me.notifications", %{})

      assert Enum.find(answer["events"], &(&1["event"] == "waiting"))["channels"]["eng-teams"]

      assert :ok = Events.session(report("s-bo", "waiting", "call:c-2", "question"))
      assert_receive {:posted, "/teams", _headers, _body, _at}, 5_000
    end
  end

  # -- helpers ------------------------------------------------------------------------------

  # Each instance's key is a transit key of its own; none outlives the test.
  defp keep(actor, attrs) do
    answer = Admin.notification_channel_put(actor, attrs)

    with {:ok, %{"created" => true}} <- answer,
         %Instance{id: id} <- Instances.get(attrs["name"]) do
      on_exit(fn -> TransitHmac.destroy(Instances.transit_name(id)) end)
    end

    answer
  end

  # A person's own, its transit key destroyed after the test as an administrator's is.
  defp own(user, attrs) do
    answer = rpc(user, "me.notifications.channel.put", %{"channel" => attrs})

    with %{"result" => %{"created" => true, "channel" => name}} <- answer,
         %Instance{id: id} <- Instances.get(name) do
      on_exit(fn -> TransitHmac.destroy(Instances.transit_name(id)) end)
    end

    answer
  end

  defp filled(preset) do
    {:ok, body} =
      Template.render(Template.preset_text(preset), Template.sample("engineering", "Sam", "@sam"))

    Jason.decode!(body)
  end

  defp webhook_deliveries,
    do: Repo.all(from(d in Delivery, where: d.instance not in ["app", "push"]))

  defp report(session, event, key, reason) do
    %{
      "session_id" => session,
      "epoch" => 1,
      "event" => event,
      "key" => key,
      "state" => "waiting",
      "reason" => reason
    }
  end

  # What a relay checks: the HMAC of `id.timestamp.body` under the secret, as Standard
  # Webhooks says, with the secret the administrator was answered.
  defp signed?("whsec_" <> encoded, headers, body) do
    key = Base.decode64!(encoded)

    mac =
      :crypto.mac(
        :hmac,
        :sha256,
        key,
        "#{headers["webhook-id"]}.#{headers["webhook-timestamp"]}.#{body}"
      )

    headers["webhook-signature"] == "v1," <> Base.encode64(mac)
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
    |> json_response(200)
  end

  defp own_address do
    {:ok, interfaces} = :inet.getifaddrs()

    allowed =
      for {_name, options} <- interfaces,
          {:addr, {_a, _b, _c, _d} = address} <- options,
          Notify.allowed?("http://#{:inet.ntoa(address)}/") == :ok,
          do: address

    case allowed do
      [address | _rest] -> address
      [] -> flunk("needs an interface with an IPv4 address the check allows, not loopback")
    end
  end

  defp bao_reachable? do
    address = Application.get_env(:troupe_plane, :transit, [])[:address]

    match?(
      {:ok, %{status: 200}},
      Req.request(method: :get, url: address <> "/v1/sys/health", retry: false)
    )
  rescue
    _ -> false
  end
end
