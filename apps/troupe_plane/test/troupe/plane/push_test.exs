defmodule Troupe.Plane.PushTest do
  @moduledoc """
  Web Push (#1315): a person's browser told a trigger's run ended with the app closed.

  The encryption against RFC 8291's own example; the key against the development OpenBao,
  for real, a transit key of the test's own; and the sender against a push service of the
  test's own, listening on one of this machine's addresses, whose messages the test
  decrypts with the browser's private key and whose tokens it checks with the plane's
  public one. Off unless the administrator turns it on, and then held to everything a
  trigger's `notify_url` is.
  """

  use Troupe.Plane.DataCase, async: false

  import Phoenix.ConnTest

  alias Troupe.Plane.{OIDC, Push, Repo, Settings, Tokens, Triggers}
  alias Troupe.Plane.Push.{Message, Subscription}
  alias Troupe.Plane.Sessions
  alias Troupe.Plane.Triggers.Notify
  alias Troupe.Protocol.Token

  @endpoint Troupe.Plane.Web.Endpoint

  @moduletag timeout: 60_000

  defmodule PushService do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init({test, status}), do: {test, status}

    @impl Plug
    def call(conn, {test, status}) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:pushed, conn.request_path, Map.new(conn.req_headers), body})
      Plug.Conn.send_resp(conn, status.(), "")
    end
  end

  setup do
    unless bao_reachable?(), do: flunk("no OpenBao; bring it up with `scripts/dev-up`")

    name = "troupe-plane-web-push-test-#{System.unique_integer([:positive])}"
    transit = Application.get_env(:troupe_plane, :transit, [])
    Application.put_env(:troupe_plane, :transit, Keyword.put(transit, :web_push_key, name))
    Application.put_env(:troupe_plane, :egress_allowed, fn _host -> true end)

    on_exit(fn ->
      Application.put_env(:troupe_plane, :transit, transit)
      Application.delete_env(:troupe_plane, :egress_allowed)
      Application.delete_env(:troupe_plane, :notify_resolver)
      Settings.invalidate()
      delete_transit_key(transit, name)
    end)

    team = team_with_grant("engineering", "dev", name: "engineering")
    ada = person("ada@example.test", ["engineering"])
    bo = person("bo@example.test", ["engineering"])

    %{team: team, ada: ada, bo: bo, transit: transit, name: name}
  end

  describe "a message's body" do
    # RFC 8291 section 5, and appendix A for the keys and the salt.
    test "is RFC 8291's example, given its keys and salt" do
      as_private = b64("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw")

      as_public =
        b64(
          "BP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A8"
        )

      ua_public =
        b64(
          "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4"
        )

      expected =
        b64(
          "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27ml" <>
            "mlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPT" <>
            "pK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN"
        )

      assert {:ok, ^expected} =
               Message.encrypt(
                 "When I grow up, I want to be a watermelon",
                 %{p256dh: ua_public, auth: b64("BTBZMqHH6r4Tts7J_aSIgg")},
                 salt: b64("DGv6ra1nlYgDCS1FRnbzlw"),
                 keys: {as_public, as_private}
               )
    end

    test "is refused for a key that is not a browser's" do
      assert {:error, _} = Message.encrypt("x", %{p256dh: <<1, 2>>, auth: <<0::128>>})
      assert {:error, _} = Message.encrypt("x", %{p256dh: browser().public, auth: <<0::64>>})
    end
  end

  describe "while it is off, as it is unless switched on" do
    test "the plane says so, takes no subscription and sends nothing", context do
      assert %{"result" => %{"enabled" => false, "public_key" => nil}} =
               rpc(context.ada, "me.push", %{})

      assert %{"error" => %{"message" => "forbidden"}} =
               rpc(context.ada, "me.push.subscribe", subscription_params(browser()))

      refute Push.reaches?(context.ada.subject)

      assert Push.deliver(context.ada.subject, "push", %{"session_id" => "s-1"}) ==
               {:error, "Web Push is switched off on this plane"}

      assert Repo.aggregate(Subscription, :count) == 0

      # It says what it takes, so a client offers the switch only to a plane that has it.
      assert %{"result" => %{"capabilities" => %{"web_push" => true}}} =
               rpc(context.ada, "initialize", %{"protocol_version" => "1"})
    end
  end

  describe "switched on" do
    setup context do
      {:ok, _} = Settings.put("web_push", "true", "root@example.test")
      context
    end

    test "gives the key a browser subscribes with, made in transit and not exportable",
         context do
      assert %{"result" => %{"enabled" => true, "public_key" => key}} =
               rpc(context.ada, "me.push", %{})

      assert <<4, _point::binary-size(64)>> = b64(key)

      assert {:ok, %{"data" => data}} = bao_read(context.transit, context.name)
      assert data["type"] == "ecdsa-p256"
      assert data["exportable"] == false
    end

    test "keeps a browser's subscription, and a second person's in that browser is theirs",
         context do
      params = subscription_params(browser())

      assert %{"result" => %{"subscribed" => true}} =
               rpc(context.ada, "me.push.subscribe", params)

      assert %{"result" => %{"subscribed" => true}} =
               rpc(context.ada, "me.push.subscribe", params)

      assert [%Subscription{user_id: ada_id}] = Repo.all(Subscription)
      assert ada_id == context.ada.id

      assert %{"result" => %{"subscribed" => true}} = rpc(context.bo, "me.push.subscribe", params)
      assert [%Subscription{user_id: bo_id}] = Repo.all(Subscription)
      assert bo_id == context.bo.id

      # Somebody else's is not theirs to forget; their own is.
      assert %{"result" => %{"removed" => false}} =
               rpc(context.ada, "me.push.unsubscribe", %{"endpoint" => params["endpoint"]})

      assert %{"result" => %{"removed" => true}} =
               rpc(context.bo, "me.push.unsubscribe", %{"endpoint" => params["endpoint"]})

      assert Repo.aggregate(Subscription, :count) == 0
    end

    test "lists a person's browsers by name and push service, never the endpoint; names and removes one by id",
         context do
      params = Map.put(subscription_params(browser()), "name", "  Laptop  ")

      assert %{"result" => %{"subscribed" => true, "id" => id}} =
               rpc(context.ada, "me.push.subscribe", params)

      assert %{"result" => %{"devices" => [device]}} = rpc(context.ada, "me.push", %{})
      assert %{"id" => ^id, "name" => "Laptop", "service" => "push.example.test"} = device
      refute inspect(device) =~ params["endpoint"]

      # Subscribing again without a name keeps the one it had.
      rpc(context.ada, "me.push.subscribe", Map.delete(params, "name"))

      assert %{"result" => %{"devices" => [%{"name" => "Laptop"}]}} =
               rpc(context.ada, "me.push", %{})

      assert %{"result" => %{"devices" => [%{"name" => "Phone"}]}} =
               rpc(context.ada, "me.push.device.set", %{"id" => id, "name" => "Phone"})

      assert %{"error" => %{"data" => %{"field" => "name"}}} =
               rpc(context.ada, "me.push.device.set", %{"id" => id, "name" => "two\nlines"})

      # Somebody else's is not theirs to name or forget.
      assert %{"error" => %{"message" => "not_found"}} =
               rpc(context.bo, "me.push.device.set", %{"id" => id, "name" => "Mine"})

      assert %{"result" => %{"removed" => false}} =
               rpc(context.bo, "me.push.unsubscribe", %{"id" => id})

      assert %{"result" => %{"devices" => []}} = rpc(context.bo, "me.push", %{})

      assert %{"result" => %{"removed" => true}} =
               rpc(context.ada, "me.push.unsubscribe", %{"id" => id})

      assert %{"result" => %{"devices" => []}} = rpc(context.ada, "me.push", %{})
    end

    test "refuses an endpoint the plane would not send to, and keys that are not a browser's",
         context do
      good = subscription_params(browser())

      for {endpoint, field} <- [
            {"http://push.example.test/send/1", "endpoint"},
            {"https://127.0.0.1/send/1", "endpoint"},
            {"https://localhost/send/1", "endpoint"},
            {"/send/1", "endpoint"}
          ] do
        assert %{"error" => %{"message" => "invalid_params", "data" => %{"field" => ^field}}} =
                 rpc(context.ada, "me.push.subscribe", %{good | "endpoint" => endpoint})
      end

      bad_key = put_in(good, ["keys", "p256dh"], Base.url_encode64(<<1, 2, 3>>, padding: false))

      assert %{"error" => %{"data" => %{"field" => "keys.p256dh"}}} =
               rpc(context.ada, "me.push.subscribe", bad_key)

      bad_auth = put_in(good, ["keys", "auth"], Base.url_encode64(<<1, 2, 3>>, padding: false))

      assert %{"error" => %{"data" => %{"field" => "keys.auth"}}} =
               rpc(context.ada, "me.push.subscribe", bad_auth)

      assert Repo.aggregate(Subscription, :count) == 0
    end
  end

  describe "a run that ended" do
    setup context do
      {:ok, _} = Settings.put("web_push", "true", "root@example.test")

      address = own_address()
      status = :atomics.new(1, [])
      :atomics.put(status, 1, 201)
      test = self()

      {:ok, listener} =
        start_supervised(
          {Bandit,
           plug: {PushService, {test, fn -> :atomics.get(status, 1) end}},
           scheme: :http,
           ip: address,
           port: 0,
           startup_log: false}
        )

      {:ok, {_address, port}} = ThousandIsland.listener_info(listener)

      Application.put_env(:troupe_plane, :notify_resolver, fn
        "push.example.test" -> [address]
        _other -> []
      end)

      {:ok, principal, _secret} =
        principal!(context.team, %{
          name: "nightly",
          profiles: ["dev"],
          sponsor: context.ada.subject
        })

      browser = browser()

      # Kept as a browser's would be, at a push service of the test's own: over http, which
      # a subscription asked for over `me.push.subscribe` is not, since a push service is
      # always https and this one cannot be.
      %Subscription{}
      |> Ecto.Changeset.change(
        user_id: context.bo.id,
        endpoint: "http://push.example.test:#{port}/send/bo",
        p256dh: Base.url_encode64(browser.public, padding: false),
        auth: Base.url_encode64(browser.auth, padding: false)
      )
      |> Repo.insert!()

      Map.merge(context, %{principal: principal, browser: browser, port: port, status: status})
    end

    test "is pushed to the browsers of the people it names, encrypted, signed, lifecycle only",
         context do
      {:ok, trigger} =
        put_trigger(context, %{
          "notify" => [context.bo.subject, context.principal.subject],
          "notify_on_end" => true
        })

      id = ended_run(trigger, "idle", "the budget ran out")

      assert Triggers.announce(id) == :ok

      assert_receive {:pushed, "/send/bo", headers, body}, 5_000
      assert headers["content-encoding"] == "aes128gcm"
      assert headers["ttl"] == "86400"
      assert headers["host"] == "push.example.test:#{context.port}"

      told = body |> decrypt(context.browser) |> Jason.decode!()
      assert told["session_id"] == id
      assert told["trigger"] == "triage"
      assert told["team"] == "engineering"
      assert told["state"] == "failed"
      assert told["failed_reason"] == "the budget ran out"

      lifecycle =
        ~w(run_id session_id team trigger state done_reason failed_reason pull_request ended_at problems)

      assert Map.keys(told) -- lifecycle == []

      # From this plane: a token for the push service's origin, signed by the key a browser
      # subscribed with.
      %{"result" => %{"public_key" => public}} = rpc(context.ada, "me.push", %{})
      "vapid t=" <> rest = headers["authorization"]
      [jwt, "k=" <> ^public] = String.split(rest, ", ")
      claims = verified!(jwt, b64(public))
      assert claims["aud"] == "http://push.example.test:#{context.port}"
      assert claims["exp"] > System.system_time(:second)
      assert is_binary(claims["sub"])

      # Nothing to a principal, which has no browser.
      refute_receive {:pushed, _path, _headers, _body}, 300
    end

    test "is pushed no more to a browser its person removed by its id", context do
      {:ok, trigger} =
        put_trigger(context, %{"notify" => [context.bo.subject], "notify_on_end" => true})

      assert %{"result" => %{"devices" => [%{"id" => id, "service" => "push.example.test"}]}} =
               rpc(context.bo, "me.push", %{})

      assert %{"result" => %{"removed" => true}} =
               rpc(context.bo, "me.push.unsubscribe", %{"id" => id})

      refute Push.reaches?(context.bo.subject)
      assert Triggers.announce(ended_run(trigger, "done")) == :ok
      refute_receive {:pushed, _path, _headers, _body}, 300
    end

    test "is pushed to nobody while it is off, or where the trigger does not ask", context do
      {:ok, trigger} = put_trigger(context, %{"notify" => [context.bo.subject]})
      assert Triggers.announce(ended_run(trigger, "done")) == :ok
      refute_receive {:pushed, _path, _headers, _body}, 300

      {:ok, trigger} =
        put_trigger(context, %{"notify" => [context.bo.subject], "notify_on_end" => true})

      {:ok, _} = Settings.put("web_push", "false", "root@example.test")
      assert Triggers.announce(ended_run(trigger, "done")) == :ok
      refute_receive {:pushed, _path, _headers, _body}, 300
    end

    test "forgets a browser whose push service says it is gone, and keeps one that failed",
         context do
      ended = %{"run" => %{"state" => "done"}}

      # A push service that failed may take it next time: a retry, and the browser kept.
      :atomics.put(context.status, 1, 500)
      assert {:error, {:retry, reason}} = Push.deliver(context.bo.subject, "push", ended)
      assert reason =~ "answered 500"
      assert_receive {:pushed, _path, _headers, _body}, 5_000
      assert Repo.aggregate(Subscription, :count) == 1

      # One that says the browser is gone: gone, and forgotten.
      :atomics.put(context.status, 1, 410)
      assert Push.deliver(context.bo.subject, "push", ended) == {:error, :gone}
      assert_receive {:pushed, _path, _headers, _body}, 5_000
      assert Repo.aggregate(Subscription, :count) == 0
      refute Push.reaches?(context.bo.subject)
    end

    test "is held to the egress allowlist, as a trigger's target is", context do
      Application.put_env(:troupe_plane, :egress_allowed, fn _host -> false end)

      assert {:error, {:retry, _reason}} =
               Push.deliver(context.bo.subject, "push", %{"run" => %{"state" => "done"}})

      refute_receive {:pushed, _path, _headers, _body}, 300
      assert Repo.aggregate(Subscription, :count) == 1
    end

    # A pod session's events are pushed too, as the plane's fixed payload (#1345).
    test "is the fixed payload for a session's event, lifecycle only", context do
      event = %{
        "id" => "s-1:call:c-1",
        "event" => "waiting",
        "session_id" => "s-1",
        "team" => "engineering",
        "trigger" => nil,
        "state" => "waiting",
        "reason" => "question",
        "link" => "/app#/session/s-1",
        "at" => "2026-12-03T10:00:00Z"
      }

      assert Push.deliver(context.bo.subject, "push", event) == :ok
      assert_receive {:pushed, "/send/bo", _headers, body}, 5_000
      assert body |> decrypt(context.browser) |> Jason.decode!() == event
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp b64(text), do: Base.url_decode64!(text, padding: false)

  # A browser's half: a P-256 key pair and a 16-byte secret.
  defp browser do
    {public, private} = :crypto.generate_key(:ecdh, :prime256v1)
    %{public: public, private: private, auth: :crypto.strong_rand_bytes(16)}
  end

  defp subscription_params(browser) do
    %{
      "endpoint" => "https://push.example.test/send/#{System.unique_integer([:positive])}",
      "keys" => %{
        "p256dh" => Base.url_encode64(browser.public, padding: false),
        "auth" => Base.url_encode64(browser.auth, padding: false)
      }
    }
  end

  # What a browser does with a message: RFC 8291 from the receiving end.
  defp decrypt(body, browser) do
    <<salt::binary-size(16), _rs::32, length::8, as_public::binary-size(length), sealed::binary>> =
      body

    secret = :crypto.compute_key(:ecdh, as_public, browser.private, :prime256v1)
    prk_key = hmac(browser.auth, secret)
    ikm = hmac(prk_key, "WebPush: info" <> <<0>> <> browser.public <> as_public <> <<1>>)
    prk = hmac(salt, ikm)
    <<cek::binary-size(16), _::binary>> = hmac(prk, "Content-Encoding: aes128gcm" <> <<0, 1>>)
    <<nonce::binary-size(12), _::binary>> = hmac(prk, "Content-Encoding: nonce" <> <<0, 1>>)

    size = byte_size(sealed) - 16
    <<ciphertext::binary-size(^size), tag::binary-size(16)>> = sealed

    plaintext =
      :crypto.crypto_one_time_aead(:aes_128_gcm, cek, nonce, ciphertext, <<>>, tag, false)

    String.trim_trailing(plaintext, <<2>>)
  end

  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)

  # An ES256 token checked against the 65-byte public key, as a push service checks it.
  defp verified!(jwt, point) do
    [header, claims, signature] = String.split(jwt, ".")
    assert %{"alg" => "ES256"} = header |> b64() |> Jason.decode!()
    <<r::256, s::256>> = b64(signature)
    der = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
    key = {{:ECPoint, point}, {:namedCurve, {1, 2, 840, 10_045, 3, 1, 7}}}
    assert :public_key.verify(header <> "." <> claims, :sha256, der, key)
    claims |> b64() |> Jason.decode!()
  end

  defp put_trigger(context, attrs) do
    base = %{
      "name" => "triage",
      "principal" => context.principal.subject,
      "profile" => "dev",
      "source" => %{"kind" => "webhook", "provider" => "generic"},
      "prompt_template" => "do the thing"
    }

    Triggers.put(context.team, Map.merge(base, attrs), "root@example.test")
  end

  defp ended_run(trigger, status, failed_reason \\ nil) do
    {:ok, revision} = Triggers.revise(trigger)
    id = "s-pushed-#{System.unique_integer([:positive])}"

    {:ok, session} =
      Sessions.create(%{id: id, owner_subject: "svc:engineering/nightly", profile: "dev"})

    {:ok, _} =
      session
      |> Ecto.Changeset.change(status: status, failed_reason: failed_reason)
      |> Repo.update()

    {:ok, _run} =
      %Triggers.Run{}
      |> Triggers.Run.changeset(%{
        trigger_id: trigger.id,
        revision_id: revision.id,
        idempotency_key: "k-#{id}",
        session_id: id,
        fired_at: DateTime.utc_now(),
        source: "webhook",
        state: "created"
      })
      |> Repo.insert()

    id
  end

  # One of this machine's own addresses that the check allows: loopback is not.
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

  defp bao_read(transit, name) do
    case Req.get(transit[:address] <> "/v1/transit/keys/#{name}",
           headers: [{"x-vault-token", transit[:token]}],
           retry: false
         ) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {status, body}}
    end
  end

  defp delete_transit_key(transit, name) do
    Req.post(transit[:address] <> "/v1/transit/keys/#{name}/config",
      headers: [{"x-vault-token", transit[:token]}],
      json: %{"deletion_allowed" => true},
      retry: false
    )

    Req.delete(transit[:address] <> "/v1/transit/keys/#{name}",
      headers: [{"x-vault-token", transit[:token]}],
      retry: false
    )
  end

  defp bao_reachable? do
    address = Application.get_env(:troupe_plane, :transit, [])[:address]

    is_binary(address) and
      match?({:ok, %{status: 200}}, Req.request(url: address <> "/v1/sys/health", retry: false))
  rescue
    _ -> false
  end
end
