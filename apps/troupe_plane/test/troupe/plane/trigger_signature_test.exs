defmodule Troupe.Plane.TriggerSignatureTest do
  @moduledoc """
  `POST /trigger/<id>` fired by a sender's signature over the body, beside the trigger's key.

  An issue tracker or a chat signs each delivery with an HMAC in a header of its own and
  sets no `Authorization` header, so before this a trigger could not be its webhook without
  a relay that checked the sender and added the bearer. The claims are that each of the
  three schemes is checked as its sender signs, against vectors computed here (and Standard
  Webhooks' own published example), that a tampered body, a stale timestamp and a missing
  header are each the same `401` as a wrong key and an unknown id, that the key still
  fires a signed trigger, and that the secret is answered once and is in no listing, audit
  row or export.

  Against the development OpenBao's transit engine, which holds each trigger's secret.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{Admin, FakePod, Fleet, Repo, TransitHmac, Triggers}
  alias Troupe.Plane.Control.{Connections, Listener}
  alias Troupe.Plane.Triggers.Signature
  alias Troupe.Plane.Web.Router

  @moduletag timeout: 60_000

  setup do
    unless bao_reachable?(), do: flunk("no OpenBao; bring it up with `scripts/dev-up`")

    start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
    start_supervised!(Connections)
    start_supervised!(Troupe.Plane.Singleton)
    start_supervised!({Listener, port: 0, verify: &FakePod.verify/1})

    {:ok, listener} =
      start_supervised({Bandit, plug: Router, scheme: :http, port: 0, startup_log: false})

    {:ok, {_address, port}} = ThousandIsland.listener_info(listener)

    team = team_with_grant("engineering", "dev", name: "engineering", budget_micros: 0)
    ada = person("ada@example.test", ["engineering"])

    {:ok, principal, _secret} =
      principal!(team, %{name: "nightly", profiles: ["dev"], sponsor: ada.subject})

    _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 12)
    {:ok, _} = Fleet.put_profile(%{name: "dev"})

    Application.put_env(:troupe_plane, :platform_admin_group, "platform")
    on_exit(fn -> Application.delete_env(:troupe_plane, :platform_admin_group) end)
    actor = Admin.actor_for(person("root@example.test", ["platform"]))

    %{url: "http://127.0.0.1:#{port}", team: team, principal: principal, actor: actor}
  end

  describe "hmac_sha256_hex" do
    test "fires on the body's HMAC in the header named, with or without sha256=", context do
      secret = "lin_wh_" <> String.duplicate("a1b2c3d4", 5)

      {:ok, made} =
        put(context, "tracker", %{
          "scheme" => "hmac_sha256_hex",
          "header" => "Linear-Signature",
          "secret" => secret
        })

      # A pasted secret is the sender's, which the caller holds already: not answered back.
      assert made.signature == %{scheme: "hmac_sha256_hex", header: "Linear-Signature"}
      assert made.trigger["has_signature"]
      assert made.trigger["signature"]["header"] == "Linear-Signature"

      trigger = Triggers.get(context.team, "tracker")
      body = ~s({"action":"create","data":{"id":"ISS-1"}})
      mac = hex_hmac(secret, body)

      assert {:ok, %{status: 202}} =
               signed(context, trigger, body, [
                 {"linear-signature", mac},
                 {"idempotency-key", "one"}
               ])

      assert {:ok, %{status: 202}} =
               signed(context, trigger, ~s({"n":2}), [
                 {"linear-signature", "sha256=" <> hex_hmac(secret, ~s({"n":2}))},
                 {"idempotency-key", "two"}
               ])

      # The same signature over a body somebody changed is refused.
      assert {:ok, %{status: 401}} =
               signed(context, trigger, ~s({"action":"remove"}), [
                 {"linear-signature", mac},
                 {"idempotency-key", "three"}
               ])

      runs = Triggers.runs(context.team)
      assert [_, _] = runs
      assert Enum.all?(runs, &(elem(&1, 0).fired_by == "trigger-signature"))
    end

    test "is refused a header it cannot sign in, and a secret too short to be one", context do
      assert {:error, %{data: %{field: "signature", reason: reason}}} =
               put(context, "tracker", %{"scheme" => "hmac_sha256_hex"})

      assert reason =~ "names the header"

      assert {:error, %{data: %{reason: reason}}} =
               put(context, "tracker", %{
                 "scheme" => "hmac_sha256_hex",
                 "header" => "Authorization"
               })

      assert reason =~ "not one a sender signs in"

      assert {:error, %{data: %{reason: reason}}} =
               put(context, "tracker", %{
                 "scheme" => "hmac_sha256_hex",
                 "header" => "X-Sig",
                 "secret" => "short"
               })

      assert reason =~ "at least 16 bytes"
      assert {:error, _} = put(context, "tracker", %{"scheme" => "md5"})

      # Refused before anything was written.
      assert Triggers.get(context.team, "tracker") == nil
    end
  end

  describe "standard_webhooks" do
    test "a minted whsec_ secret, answered once, and v1 over id.timestamp.body", context do
      {:ok, made} = put(context, "svix", %{"scheme" => "standard_webhooks"})

      assert %{scheme: "standard_webhooks", header: "webhook-signature", secret: secret} =
               made.signature

      assert "whsec_" <> encoded = secret
      key = Base.decode64!(encoded)
      trigger = Triggers.get(context.team, "svix")

      body = ~s({"type":"issue.opened"})
      now = Integer.to_string(System.os_time(:second))
      good = standard(key, "msg_1", now, body)

      # Several signatures are allowed, and one that matches is enough.
      headers = [
        {"webhook-id", "msg_1"},
        {"webhook-timestamp", now},
        {"webhook-signature", "v1,#{Base.encode64(:crypto.strong_rand_bytes(32))} #{good}"}
      ]

      assert {:ok, %{status: 202, body: first}} = signed(context, trigger, body, headers)

      # The sender's message id stands in for an Idempotency-Key: its retry is the same run.
      assert {:ok, %{status: 202, body: again}} = signed(context, trigger, body, headers)
      assert again["run"]["id"] == first["run"]["id"]
      assert [_one] = Triggers.runs(context.team)

      # Five minutes and more off the plane's clock is a delivery recorded and sent again.
      stale = Integer.to_string(System.os_time(:second) - 301)

      assert {:ok, %{status: 401}} =
               signed(context, trigger, body, [
                 {"webhook-id", "msg_2"},
                 {"webhook-timestamp", stale},
                 {"webhook-signature", standard(key, "msg_2", stale, body)}
               ])

      # A different body under the same signature.
      assert {:ok, %{status: 401}} = signed(context, trigger, ~s({"type":"x"}), headers)
    end

    test "checks the specification's own example", context do
      secret = "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw"

      {:ok, _made} = put(context, "svix", %{"scheme" => "standard_webhooks", "secret" => secret})
      trigger = Triggers.get(context.team, "svix")

      headers = %{
        "webhook-id" => "msg_p5jXN8AQM9LWM0D4loKWxJek",
        "webhook-timestamp" => "1614265330",
        "webhook-signature" => "v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE="
      }

      body = ~s({"test": 2432232314})
      signature = Triggers.signature(trigger)

      assert :ok = Signature.verify(signature, trigger.id, headers, body, 1_614_265_330)

      assert :refused =
               Signature.verify(signature, trigger.id, headers, body <> " ", 1_614_265_330)

      assert :refused =
               Signature.verify(signature, trigger.id, headers, body, 1_614_265_331 + 300)
    end
  end

  describe "slack_v0" do
    test "needs the secret Slack issues, answers its challenge, and fires on v0", context do
      assert {:error, %{data: %{reason: reason}}} =
               put(context, "chat", %{"scheme" => "slack_v0"})

      assert reason =~ "Slack issues the signing secret"

      secret = "8f742231b10e8888abcd99edabcd00d1"
      {:ok, made} = put(context, "chat", %{"scheme" => "slack_v0", "secret" => secret})
      assert made.signature == %{scheme: "slack_v0", header: "X-Slack-Signature"}
      trigger = Triggers.get(context.team, "chat")

      challenge =
        ~s({"token":"t","challenge":"3eZbrw1aBm2rZgRNFdxV2595E9CY3gmdALWMmHkvFXO7tYXAYM8P","type":"url_verification"})

      assert {:ok, %{status: 200, body: %{"challenge" => answered}}} =
               signed(context, trigger, challenge, slack(secret, challenge))

      assert answered == "3eZbrw1aBm2rZgRNFdxV2595E9CY3gmdALWMmHkvFXO7tYXAYM8P"
      assert Triggers.runs(context.team) == []

      # An unsigned challenge is refused like anything else unsigned.
      assert {:ok, %{status: 401}} = signed(context, trigger, challenge, [])

      event = ~s({"type":"event_callback","event":{"type":"app_mention","text":"hi"}})
      assert {:ok, %{status: 202}} = signed(context, trigger, event, slack(secret, event))
      assert [_one] = Triggers.runs(context.team)

      stale = System.os_time(:second) - 600
      assert {:ok, %{status: 401}} = signed(context, trigger, event, slack(secret, event, stale))
    end
  end

  describe "the door" do
    test "takes the key or the signature, and says one thing to every refusal", context do
      secret = String.duplicate("s3cr3t-", 4)

      {:ok, made} =
        put(context, "both", %{
          "scheme" => "hmac_sha256_hex",
          "header" => "X-Signature",
          "secret" => secret
        })

      trigger = Triggers.get(context.team, "both")
      body = ~s({"k":"v"})

      # The key still fires a trigger that checks a signature.
      assert {:ok, %{status: 202}} = keyed(context, trigger.id, made.key, body)

      # A wrong key beside a good signature: the signature passes.
      assert {:ok, %{status: 202}} =
               signed(context, trigger, ~s({"k":"w"}), [
                 {"authorization", "Bearer twk_wrong"},
                 {"x-signature", hex_hmac(secret, ~s({"k":"w"}))}
               ])

      refusals = [
        # a wrong signature
        signed(context, trigger, body, [{"x-signature", hex_hmac("wrong-secret-1234", body)}]),
        # its header missing
        signed(context, trigger, body, []),
        # not hex at all
        signed(context, trigger, body, [{"x-signature", "nonsense"}]),
        # a wrong key
        keyed(context, trigger.id, "twk_wrong", body),
        # an unknown id, signed with the right secret
        post(context, "/trigger/#{Ecto.UUID.generate()}", body, [
          {"x-signature", hex_hmac(secret, body)}
        ]),
        # not an id
        post(context, "/trigger/not-a-uuid", body, [{"x-signature", hex_hmac(secret, body)}])
      ]

      answers = Enum.map(refusals, fn {:ok, response} -> {response.status, response.body} end)
      assert [{401, _body}] = Enum.uniq(answers)
    end
  end

  describe "rotation" do
    test "by which: a new signature secret ends the old one, and the key is left", context do
      {:ok, made} = put(context, "svix", %{"scheme" => "standard_webhooks"})
      trigger = Triggers.get(context.team, "svix")
      old = key_of(made.signature.secret)
      body = ~s({"a":1})

      assert {:ok, rotated} =
               Admin.trigger_key_rotate(context.actor, "engineering", "svix", "signature", nil)

      assert rotated.which == "signature"
      assert %{scheme: "standard_webhooks", secret: "whsec_" <> _} = rotated.signature
      new = key_of(rotated.signature.secret)

      assert {:ok, %{status: 401}} = signed(context, trigger, body, standard_headers(old, body))
      assert {:ok, %{status: 202}} = signed(context, trigger, body, standard_headers(new, body))

      # The key was not touched, and a rotation of the key leaves the signature.
      assert {:ok, %{status: 202}} = keyed(context, trigger.id, made.key, ~s({"b":2}))
      assert {:ok, key} = Admin.trigger_key_rotate(context.actor, "engineering", "svix")
      assert Map.has_key?(key, :key)
      assert Triggers.signature(Triggers.get(context.team, "svix"))

      assert {:ok, %{status: 202}} =
               signed(context, trigger, ~s({"c":3}), standard_headers(new, ~s({"c":3})))

      assert {:error, %{message: "invalid_params"}} =
               Admin.trigger_key_rotate(context.actor, "engineering", "svix", "both", nil)

      # Rotated to another scheme, which needs its header.
      assert {:error, %{data: %{reason: reason}}} =
               Admin.trigger_key_rotate(context.actor, "engineering", "svix", "signature", %{
                 "scheme" => "hmac_sha256_hex"
               })

      assert reason =~ "names the header"

      {:ok, rows} = Admin.audit_list(context.actor, subject_id: "engineering/svix")

      assert Enum.any?(
               rows,
               &(&1.action == "trigger.key.rotate" and &1.detail["which"] == "signature" and
                   &1.detail["had_signature"] == true)
             )
    end

    test "is refused on a trigger that takes no key, and a change of source drops it", context do
      trigger!(context, "nightly", %{"kind" => "schedule", "cron" => "0 3 * * *"})

      assert {:error, %{data: %{reason: reason}}} =
               Admin.trigger_key_rotate(context.actor, "engineering", "nightly", "signature", %{
                 "scheme" => "standard_webhooks"
               })

      assert reason =~ "is fired by its schedule"

      {:ok, made} = put(context, "svix", %{"scheme" => "standard_webhooks"})
      trigger = Triggers.get(context.team, "svix")
      key = key_of(made.signature.secret)

      {:ok, scheduled} =
        Triggers.put(
          context.team,
          %{"name" => "svix", "source" => %{"kind" => "schedule", "cron" => "0 3 * * *"}},
          "root@example.test"
        )

      refute scheduled.signature_version
      refute Triggers.trigger_json(scheduled)["has_signature"]
      assert gone?(trigger.id)

      assert {:ok, %{status: 401}} =
               signed(context, trigger, ~s({"a":1}), standard_headers(key, ~s({"a":1})))
    end

    test "null removes it, and deleting the trigger takes its secret out of transit", context do
      {:ok, _} = put(context, "svix", %{"scheme" => "standard_webhooks"})
      trigger = Triggers.get(context.team, "svix")
      assert {:ok, _mac} = transit_hmac(trigger.id, "x")

      assert {:ok, removed} =
               Admin.trigger_put(context.actor, %{
                 "team" => "engineering",
                 "name" => "svix",
                 "signature" => nil
               })

      refute removed.trigger["has_signature"]
      assert gone?(trigger.id)

      {:ok, _} = put(context, "svix", %{"scheme" => "standard_webhooks"})
      assert {:ok, _mac} = transit_hmac(trigger.id, "x")
      assert {:ok, _} = Admin.trigger_delete(context.actor, "engineering", "svix")
      assert gone?(trigger.id)
    end
  end

  describe "the secret" do
    test "is in no listing and no audit row, which say the scheme and header", context do
      {:ok, made} = put(context, "svix", %{"scheme" => "standard_webhooks"})
      secret = made.signature.secret
      "whsec_" <> encoded = secret

      {:ok, [listed]} = Admin.triggers_list(context.actor, "engineering")
      assert listed["signature"]["scheme"] == "standard_webhooks"
      assert listed["signature"]["header"] == "webhook-signature"
      refute listed |> Jason.encode!() |> String.contains?(encoded)

      {:ok, rows} = Admin.audit_list(context.actor, subject_id: "engineering/svix")
      refute rows |> Jason.encode!() |> String.contains?(encoded)

      assert Enum.any?(
               rows,
               &(&1.detail["__signature__"] == %{
                   "scheme" => "standard_webhooks",
                   "header" => "webhook-signature",
                   "minted" => true
                 })
             )

      # Nor in the row: the columns are the scheme, the header and transit's version.
      row = Repo.get!(Triggers.Trigger, made.trigger["id"])
      refute row |> inspect() |> String.contains?(encoded)
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp put(context, name, signature) do
    Admin.trigger_put(context.actor, %{
      "team" => "engineering",
      "name" => name,
      "principal" => context.principal.subject,
      "profile" => "dev",
      "source" => %{"kind" => "webhook", "provider" => "generic"},
      "prompt_template" => "do the thing",
      "visibility" => "private",
      "signature" => signature
    })
    |> tap(fn
      {:ok, made} -> on_exit(fn -> Signature.destroy(made.trigger["id"]) end)
      _refused -> :ok
    end)
  end

  defp trigger!(context, name, source) do
    {:ok, trigger} =
      Triggers.put(
        context.team,
        %{
          "name" => name,
          "principal" => context.principal.subject,
          "profile" => "dev",
          "source" => source,
          "prompt_template" => "do the thing",
          "visibility" => "private"
        },
        "root@example.test"
      )

    trigger
  end

  defp signed(context, trigger, body, headers),
    do: post(context, "/trigger/#{trigger.id}", body, headers)

  defp keyed(context, id, key, body),
    do: post(context, "/trigger/#{id}", body, [{"authorization", "Bearer " <> key}])

  # The body as bytes, so the signature is over exactly what is sent.
  defp post(context, path, body, headers) do
    Req.request(
      method: :post,
      url: context.url <> path,
      body: body,
      headers: [{"content-type", "application/json"} | headers],
      decode_body: true,
      retry: false
    )
  end

  defp hex_hmac(secret, body),
    do: :hmac |> :crypto.mac(:sha256, secret, body) |> Base.encode16(case: :lower)

  defp standard(key, id, timestamp, body),
    do: "v1," <> Base.encode64(:crypto.mac(:hmac, :sha256, key, "#{id}.#{timestamp}.#{body}"))

  defp standard_headers(key, body) do
    id = "msg_" <> Integer.to_string(System.unique_integer([:positive]))
    now = Integer.to_string(System.os_time(:second))

    [
      {"webhook-id", id},
      {"webhook-timestamp", now},
      {"webhook-signature", standard(key, id, now, body)}
    ]
  end

  defp slack(secret, body, at \\ System.os_time(:second)) do
    mac = :hmac |> :crypto.mac(:sha256, secret, "v0:#{at}:#{body}") |> Base.encode16(case: :lower)
    [{"x-slack-request-timestamp", Integer.to_string(at)}, {"x-slack-signature", "v0=" <> mac}]
  end

  defp key_of("whsec_" <> encoded), do: Base.decode64!(encoded)

  defp transit_hmac(id, input),
    do: TransitHmac.hmac(Signature.transit_name(id), input)

  # Transit answers an HMAC under a key it has not got with a 400 that says so.
  defp gone?(id) do
    match?(
      {:error, {:unexpected_status, 400, %{"errors" => ["encryption key not found" | _]}}},
      transit_hmac(id, "x")
    )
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
