defmodule Troupe.Plane.ChannelContentTest do
  @moduledoc """
  An agent's post to a channel (#1682): only a channel an administrator marked takes it,
  in its preset's shape and signed; never from a sensitive session unless the channel is
  marked for that too; once per call, with a day's limit; and the audit holds the bytes and
  never the text. Against the development OpenBao's transit engine and a receiver on one of
  this machine's own addresses.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{Admin, Audit, Repo, Sessions, TransitHmac}
  alias Troupe.Plane.Notifications.{Content, ContentPost, Instances}
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Triggers.Notify

  @moduletag timeout: 120_000

  defmodule Receiver do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(test), do: test

    @impl Plug
    def call(conn, test) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:posted, conn.request_path, Map.new(conn.req_headers), body})
      status = if conn.request_path == "/broken", do: 500, else: 200
      Plug.Conn.send_resp(conn, status, "")
    end
  end

  setup do
    unless bao_reachable?(), do: flunk("no OpenBao; bring it up with `scripts/dev-up`")

    Application.put_env(:troupe_plane, :egress_allowed, fn _host -> true end)
    on_exit(fn -> Application.delete_env(:troupe_plane, :egress_allowed) end)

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

    {:ok, _} =
      Sessions.create(%{
        id: "s-bo",
        owner_subject: bo.subject,
        profile: "dev",
        team_id: engineering.id
      })

    %{
      url: "http://#{:inet.ntoa(address)}:#{port}",
      bo: bo,
      root: %{subject: "root@example.test", role: :platform_admin, teams: []}
    }
  end

  defp channel(ctx, name, attrs) do
    attrs =
      Map.merge(
        %{"name" => name, "url" => "#{ctx.url}/#{name}", "accepts_content" => true},
        Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
      )

    {:ok, made} = Admin.notification_channel_put(ctx.root, attrs)

    on_exit(fn ->
      TransitHmac.destroy(Instances.transit_name(Instances.get(name) || %{id: name}))
    end)

    made
  end

  defp post(ctx, params, overrides \\ %{}) do
    session = Repo.get(Session, "s-bo")

    caller =
      Map.merge(%{owner: ctx.bo, session: session, session_id: "s-bo", via: "pod"}, overrides)

    Content.post(
      caller,
      Map.merge(%{"call_id" => Ecto.UUID.generate(), "agent" => "agent:build"}, params)
    )
  end

  defp refused({:error, %{data: %{reason: reason}}}), do: reason

  test "a marked channel takes the text through its preset, signed", ctx do
    for preset <- ~w(troupe slack teams rocketchat) do
      name = "to-#{preset}"
      channel(ctx, name, preset: preset)

      assert {:ok, %{"posted" => true, "channel" => ^name}} =
               post(ctx, %{"channel" => name, "text" => "The nightly run found two problems."})

      assert_receive {:posted, "/" <> ^name, headers, body}, 10_000
      assert body =~ "The nightly run found two problems."
      assert "msg_" <> _ = headers["webhook-id"]
      assert "v1," <> _ = headers["webhook-signature"]
    end
  end

  test "an unmarked one, another team's and a person's own are refused, naming those that take posts",
       ctx do
    channel(ctx, "finance", [])
    channel(ctx, "notices", accepts_content: false)
    channel(ctx, "docs-room", team: "docs")
    own = channel(ctx, "mine", [])
    refute own == nil

    Repo.update_all(
      from(i in Troupe.Plane.Notifications.Instance, where: i.name == "mine"),
      set: [user_id: ctx.bo.id]
    )

    for name <- ~w(notices docs-room mine nowhere) do
      assert refused(post(ctx, %{"channel" => name, "text" => "hello"})) ==
               "no channel named #{name} takes posts from this session; these do: finance"
    end

    refute_receive {:posted, _, _, _}, 200
  end

  test "with no channel marked the refusal says where one is marked", ctx do
    assert refused(post(ctx, %{"channel" => "finance", "text" => "hello"})) =~
             "no channel takes posts from this session; an administrator marks one"
  end

  test "a sensitive session is refused by its row and by the pod's word alike", ctx do
    channel(ctx, "finance", [])

    sentence =
      "this session is sensitive, and finance does not take posts from sensitive sessions"

    assert refused(post(ctx, %{"channel" => "finance", "text" => "x", "sensitive" => true})) ==
             sentence

    Repo.update_all(from(s in Session, where: s.id == "s-bo"),
      set: [sensitive_at: DateTime.utc_now(), sensitive_by: "mcp.records.read"]
    )

    assert refused(post(ctx, %{"channel" => "finance", "text" => "x"})) == sentence
    refute_receive {:posted, _, _, _}, 200
  end

  test "a channel marked for sensitive sessions takes it", ctx do
    channel(ctx, "finance", accepts_sensitive: true)

    assert {:ok, %{"posted" => true}} =
             post(ctx, %{"channel" => "finance", "text" => "x", "sensitive" => true})
  end

  test "the audit holds bytes and no text", ctx do
    channel(ctx, "finance", [])
    {:ok, _} = post(ctx, %{"channel" => "finance", "text" => "zebra-quartz", "title" => "Sums"})

    assert [entry] = Enum.filter(Audit.list(), &(&1.action == "channel.post"))
    assert entry.subject_id == "finance"
    assert entry.actor == "bo@example.test"

    assert %{"bytes" => 12, "outcome" => "posted", "session" => "s-bo", "agent" => "agent:build"} =
             entry.detail

    refute inspect(entry.detail) =~ "zebra"
    refute inspect(entry.detail) =~ "Sums"
    refute inspect(entry.detail) =~ ctx.url
  end

  test "the same call twice posts once, and a failure is not sent again", ctx do
    channel(ctx, "finance", [])
    channel(ctx, "broken", [])
    again = %{"channel" => "finance", "text" => "once", "call_id" => "c-1"}

    assert {:ok, %{"posted" => true}} = post(ctx, again)
    assert {:ok, %{"posted" => true, "repeated" => true}} = post(ctx, again)
    assert_receive {:posted, "/finance", _, _}, 10_000

    failing = %{"channel" => "broken", "text" => "once", "call_id" => "c-2"}
    assert refused(post(ctx, failing)) =~ "answered 500"
    assert refused(post(ctx, failing)) =~ "answered 500"
    assert_receive {:posted, "/broken", _, _}, 10_000
    refute_receive {:posted, _, _, _}, 200

    # A row left at sending is a post that may have gone out.
    Repo.update_all(from(p in ContentPost, where: p.call_id == "c-2"), set: [outcome: "sending"])
    assert refused(post(ctx, failing)) =~ "may have been posted"
  end

  test "the twenty-first in a day is refused", ctx do
    channel(ctx, "finance", [])

    for n <- 1..20 do
      assert {:ok, _} = post(ctx, %{"channel" => "finance", "text" => "post #{n}"})
    end

    assert refused(post(ctx, %{"channel" => "finance", "text" => "one more"})) ==
             "this session has made its 20 posts of the last 24 hours"
  end

  test "3,001 characters are refused, not cut, and so are no text and a long title", ctx do
    channel(ctx, "finance", [])

    assert refused(post(ctx, %{"channel" => "finance", "text" => String.duplicate("a", 3001)})) =~
             "the text is 3001 characters"

    assert refused(post(ctx, %{"channel" => "finance", "text" => "  "})) == "the text is empty"

    assert refused(
             post(ctx, %{
               "channel" => "finance",
               "text" => "a",
               "title" => String.duplicate("t", 151)
             })
           ) =~ "the title is 151 characters"

    refute_receive {:posted, _, _, _}, 200
    assert {:ok, _} = post(ctx, %{"channel" => "finance", "text" => String.duplicate("a", 3000)})
  end

  test "@all reaches nobody in Rocket.Chat", ctx do
    channel(ctx, "room", preset: "rocketchat")

    {:ok, _} =
      post(ctx, %{"channel" => "room", "text" => "@all and @here, look", "title" => "@All"})

    assert_receive {:posted, "/room", _, body}, 10_000
    refute body =~ ~r/@(all|here)/i
    assert body =~ "@\u200Ball"
  end

  test "works while chat_channels is off, and a daemon's post counts against its person", ctx do
    channel(ctx, "finance", [])

    assert {:ok, _} =
             post(ctx, %{"channel" => "finance", "text" => "from a laptop"}, %{
               via: "laptop",
               session: nil,
               session_id: "local-1"
             })

    assert_receive {:posted, "/finance", _, _}, 10_000
    assert [%ContentPost{via: "laptop", session_id: "local-1"}] = Repo.all(ContentPost)
  end

  test "an owner who may not use the plane posts nothing", ctx do
    channel(ctx, "finance", [])

    assert refused(post(ctx, %{"channel" => "finance", "text" => "x"}, %{owner: nil})) =~
             "may not use this plane"
  end

  test "a template with no {{summary}} cannot be marked, and a marked one takes none", ctx do
    assert {:error, %{data: %{field: "template", reason: reason}}} =
             Admin.notification_channel_put(ctx.root, %{
               "name" => "bare",
               "url" => "#{ctx.url}/bare",
               "template" => ~s({"text": "{{title}}"}),
               "accepts_content" => true
             })

    assert reason =~ "{{summary}}"

    channel(ctx, "finance", [])

    assert {:error, %{data: %{field: "template"}}} =
             Admin.notification_channel_put(ctx.root, %{
               "name" => "finance",
               "template" => ~s({"text": "{{title}}"})
             })
  end

  test "the second mark is only with the first, and goes off with it", ctx do
    assert {:error, %{data: %{field: "accepts_sensitive"}}} =
             Admin.notification_channel_put(ctx.root, %{
               "name" => "x",
               "url" => "#{ctx.url}/x",
               "accepts_sensitive" => true
             })

    channel(ctx, "finance", accepts_sensitive: true)

    {:ok, %{"channel" => off, "changes" => changes}} =
      Admin.notification_channel_put(ctx.root, %{"name" => "finance", "accepts_content" => false})

    assert off["accepts_content"] == false and off["accepts_sensitive"] == false
    assert Map.has_key?(changes, "accepts_content")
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
