defmodule Troupe.Plane.ArtifactStateTest do
  @moduledoc """
  An artifact's shared state document (#1489): one JSON document per artifact, read and
  saved by whoever may open it, compare-and-set on its `version`, audited without its
  content, gone with the artifact, laid into a session's wake, and reached by a page opened
  on its own at the artifacts host's `/_state` under the page's own key.

  Through `Harness`, as `/rpc` reaches the methods, and over a real socket against the
  artifacts host's own listener for `/_state` and `/_bridge.js`.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.ObjectStore
  alias Troupe.Plane.{Admin, Audit, Harness, Repo, Settings}
  alias Troupe.Plane.Artifacts.{Retention, State, States}
  alias Troupe.Plane.Web.Artifacts, as: Host
  alias Troupe.Plane.Web.Artifacts.CSP
  alias Troupe.Plane.Web.Endpoint

  @moduletag timeout: 60_000

  setup do
    Application.put_env(:troupe_plane, :base_url, "https://plane.example.test")
    Application.put_env(:troupe_plane, :artifacts, url: "https://artifacts.example.test")

    on_exit(fn ->
      Application.delete_env(:troupe_plane, :base_url)
      Application.delete_env(:troupe_plane, :artifacts)
      ObjectStore.delete_prefix(ObjectStore.from_env(), "artifacts/")
    end)

    _engineering = team_with_grant("engineering", "dev", name: "engineering")
    _research = team_with_grant("research", "lab", name: "research")
    ada = person("ada@example.test", ["engineering"])

    {:ok, page} =
      call(ada, "artifact.publish", %{
        "title" => "Checklist",
        "kind" => "html",
        "teams" => ["engineering"],
        "session_id" => "s-checklist",
        "files" => [
          %{
            "path" => "index.html",
            "bytes" => Base.encode64("<h1>List</h1>"),
            "content_type" => "text/html"
          }
        ]
      })

    %{
      ada: ada,
      bo: person("bo@example.test", ["engineering"]),
      cy: person("cy@example.test", ["research"]),
      page: page
    }
  end

  defp as(user), do: %{user: user, platform_admin?: Admin.actor_for(user).role == :platform_admin}
  defp call(user, method, params), do: Harness.call(method, params, as(user))

  defp get_state(user, id), do: call(user, "artifact.state.get", %{"artifact" => id})

  defp put_state(user, id, document, version),
    do:
      call(user, "artifact.state.put", %{
        "artifact" => id,
        "document" => document,
        "version" => version
      })

  describe "the methods" do
    test "a fresh artifact has none: document null, version 0", context do
      assert {:ok, row} = get_state(context.ada, context.page["id"])

      assert row == %{
               "artifact" => context.page["id"],
               "document" => nil,
               "version" => 0,
               "updated_by" => nil,
               "updated_at" => nil
             }
    end

    test "a save is read back by every reader, with who saved it and when", context do
      id = context.page["id"]

      assert {:ok, saved} = put_state(context.bo, id, %{"done" => [1, 3]}, 0)
      assert saved["version"] == 1
      assert saved["document"] == %{"done" => [1, 3]}
      assert saved["updated_by"]["subject"] == context.bo.subject

      assert {:ok, read} = get_state(context.ada, id)
      assert read["document"] == %{"done" => [1, 3]}
      assert read["version"] == 1
      assert read["updated_by"]["subject"] == context.bo.subject
      assert %DateTime{} = read["updated_at"]

      assert {:ok, %{"version" => 2}} = put_state(context.ada, id, %{"done" => [1, 2, 3]}, 1)
    end

    test "a save over a stale version is refused with the row as it is now, and nothing saved",
         context do
      id = context.page["id"]
      {:ok, _} = put_state(context.ada, id, %{"done" => [1]}, 0)
      {:ok, _} = put_state(context.bo, id, %{"done" => [1, 2]}, 1)

      assert {:error, %{message: "conflict", data: now}} =
               put_state(context.ada, id, %{"done" => []}, 1)

      assert now["reason"] == "version_mismatch"
      assert now["version"] == 2
      assert now["document"] == %{"done" => [1, 2]}
      assert now["updated_by"]["subject"] == context.bo.subject

      # A first save is over 0: a second first save loses to it.
      assert {:error, %{message: "conflict", data: %{"version" => 2}}} =
               put_state(context.bo, id, %{}, 0)

      assert {:ok, %{"version" => 2, "document" => %{"done" => [1, 2]}}} =
               get_state(context.ada, id)
    end

    test "is refused to somebody who may not open the artifact, as there being none", context do
      id = context.page["id"]
      assert {:error, %{message: "not_found"}} = get_state(context.cy, id)
      assert {:error, %{message: "not_found"}} = put_state(context.cy, id, %{"x" => 1}, 0)
      assert {:ok, %{"version" => 0}} = get_state(context.ada, id)
    end

    test "a document over 256 KiB, or null, is refused in a sentence", context do
      id = context.page["id"]
      big = %{"text" => String.duplicate("a", 256 * 1024)}

      assert {:error, %{message: "invalid_params", data: %{reason: reason}}} =
               put_state(context.ada, id, big, 0)

      assert reason =~ "at most 256 KiB of JSON; this one is 257 KiB"

      assert {:error, %{message: "invalid_params", data: %{field: "document"}}} =
               put_state(context.ada, id, nil, 0)

      assert {:error, %{message: "invalid_params", data: %{field: "version"}}} =
               put_state(context.ada, id, %{}, "one")

      assert {:ok, %{"version" => 0}} = get_state(context.ada, id)
    end

    test "every save is audited with its size and version, never the document", context do
      id = context.page["id"]
      {:ok, _} = put_state(context.bo, id, %{"note" => "private words"}, 0)

      assert [row] = Enum.filter(Audit.list(), &(&1.action == "artifact.state.put"))
      assert row.actor == context.bo.subject
      assert row.subject_id == id
      assert row.detail == %{"bytes" => byte_size(~s({"note":"private words"})), "version" => 1}
    end

    test "a republish leaves it alone and a save makes no version", context do
      id = context.page["id"]
      {:ok, _} = put_state(context.ada, id, %{"done" => [1]}, 0)

      {:ok, %{"version" => 2}} =
        call(context.ada, "artifact.publish", %{
          "id" => id,
          "title" => "Checklist",
          "kind" => "html",
          "files" => [
            %{
              "path" => "index.html",
              "bytes" => Base.encode64("<h1>List 2</h1>"),
              "content_type" => "text/html"
            }
          ]
        })

      assert {:ok, %{"version" => 1, "document" => %{"done" => [1]}}} = get_state(context.ada, id)
      {:ok, _} = put_state(context.ada, id, %{"done" => [1, 2]}, 1)
      assert {:ok, %{"version" => 2}} = call(context.ada, "artifact.get", %{"id" => id})
    end
  end

  describe "gone with the artifact" do
    test "a delete takes it", context do
      id = context.page["id"]
      {:ok, _} = put_state(context.ada, id, %{"done" => [1]}, 0)
      assert Repo.get(State, id)

      assert {:ok, %{"deleted" => true}} = call(context.ada, "artifact.delete", %{"id" => id})
      assert Repo.get(State, id) == nil
    end

    test "retention's removal takes it", context do
      id = context.page["id"]
      {:ok, _} = put_state(context.ada, id, %{"done" => [1]}, 0)
      {:ok, _} = Settings.put("artifacts_keep_unopened_days", "30", "root")
      then = DateTime.add(DateTime.utc_now(), -40 * 86_400, :second)

      Repo.update_all(
        from(a in Troupe.Plane.Artifacts.Artifact, where: a.id == ^id),
        set: [updated_at: then, opened_at: nil]
      )

      assert %{artifacts: 1} = Retention.sweep()
      assert Repo.get(State, id) == nil
    end
  end

  describe "a session's wake" do
    test "carries the state of each artifact the session published that has one", context do
      id = context.page["id"]
      assert States.of_session("s-checklist") == []

      {:ok, _} = put_state(context.bo, id, %{"done" => [2]}, 0)

      assert [state] = States.of_session("s-checklist")
      assert state["artifact"] == id
      assert state["title"] == "Checklist"
      assert state["document"] == %{"done" => [2]}
      assert state["version"] == 1
      assert States.of_session("s-other") == []
    end
  end

  describe "the artifacts host" do
    setup context do
      {:ok, pid} =
        start_supervised(
          {Bandit, plug: Host, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
      Map.put(context, :host, "http://127.0.0.1:#{port}")
    end

    defp secret, do: Application.get_env(:troupe_plane, Endpoint)[:secret_key_base]

    defp key(subject, id, n, signed_at \\ System.system_time(:second)),
      do:
        Plug.Crypto.sign(
          secret(),
          "troupe artifact files",
          %{"s" => subject, "a" => id, "v" => n}, signed_at: signed_at)

    defp state_url(context, user, opts \\ []) do
      id = Keyword.get(opts, :artifact, context.page["id"])
      k = Keyword.get(opts, :key, key(user.subject, id, 1))
      "#{context.host}/_state?a=#{id}&v=1&k=#{k}"
    end

    defp request(method, url, body \\ nil) do
      opts = [
        method: method,
        url: url,
        redirect: false,
        retry: false,
        headers: [{"origin", "null"}]
      ]

      opts = if body, do: Keyword.put(opts, :json, body), else: opts
      Req.request!(opts)
    end

    defp header(response, name), do: response |> Req.Response.get_header(name) |> List.first()

    test "reads and saves under a page's key, to an origin of no site, without credentials",
         context do
      url = state_url(context, context.bo)

      fresh = request(:get, url)
      assert fresh.status == 200
      assert fresh.body["version"] == 0
      assert header(fresh, "access-control-allow-origin") == "*"
      assert header(fresh, "access-control-allow-credentials") == nil
      assert header(fresh, "cache-control") == "no-store"

      saved = request(:put, url, %{"document" => %{"done" => [4]}, "version" => 0})
      assert saved.status == 200
      assert saved.body["version"] == 1
      assert saved.body["updated_by"]["subject"] == context.bo.subject

      stale = request(:put, url, %{"document" => %{"done" => []}, "version" => 0})
      assert stale.status == 409
      assert stale.body["error"] == "version_mismatch"
      assert stale.body["version"] == 1
      assert stale.body["document"] == %{"done" => [4]}

      preflight = request(:options, url)
      assert preflight.status == 204
      assert header(preflight, "access-control-allow-methods") =~ "PUT"
      assert header(preflight, "access-control-allow-headers") =~ "content-type"
    end

    test "is refused under an expired key, another artifact's key, and somebody who may not open it",
         context do
      old = key(context.bo.subject, context.page["id"], 1, System.system_time(:second) - 7200)
      expired = request(:get, state_url(context, context.bo, key: old))
      assert expired.status == 401
      assert expired.body["error"] == "expired"
      assert expired.body["reason"] =~ "reload the page"

      {:ok, other} =
        call(context.ada, "artifact.publish", %{
          "title" => "Other",
          "kind" => "html",
          "teams" => ["engineering"],
          "files" => [
            %{
              "path" => "index.html",
              "bytes" => Base.encode64("<p>"),
              "content_type" => "text/html"
            }
          ]
        })

      theirs = key(context.bo.subject, other["id"], 1)
      assert request(:get, state_url(context, context.bo, key: theirs)).status == 404

      put =
        request(:put, state_url(context, context.cy), %{"document" => %{"x" => 1}, "version" => 0})

      assert put.status == 404
      assert request(:get, "#{context.host}/_state").status == 404
      assert {:ok, %{"version" => 0}} = get_state(context.ada, context.page["id"])
    end

    test "a body that is not a save, or too large, is refused in words", context do
      url = state_url(context, context.ada)

      bad = Req.request!(method: :put, url: url, body: "not json", retry: false)
      assert bad.status == 400
      assert bad.body["reason"] =~ "A save is JSON"

      big = request(:put, url, %{"document" => String.duplicate("a", 400 * 1024), "version" => 0})
      assert big.status == 413
      assert big.body["reason"] =~ "at most 256 KiB"
    end

    test "the policy names /_state in connect-src and nothing else new; /_bridge.js is served",
         context do
      response = request(:get, "#{context.host}/_bridge.js")
      assert response.status == 200
      assert header(response, "content-type") =~ "text/javascript"
      assert response.body =~ "window.troupe.state"

      connect =
        response
        |> header("content-security-policy")
        |> String.split("; ")
        |> Enum.find(&String.starts_with?(&1, "connect-src "))

      assert connect == "connect-src 'self' https://artifacts.example.test/_state"
      assert CSP.policy(nil) =~ "connect-src 'self' https://artifacts.example.test/_state;"
    end
  end
end
