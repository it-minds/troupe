defmodule Troupe.Plane.AdminMCPCallTest do
  @moduledoc """
  `admin.mcp.call` (#1378): a platform admin's test call of one of a profile's MCP tools,
  made on a pod of the profile, never on the plane. The plane finds the server among the
  ones the profile's pods load, pushes `mcp.probe` to a pod that answers, adds the cluster
  policy's word on the host to the connection step, and audits who called what and how it
  went, never the arguments or the answer. A `person` server is explained without a push,
  and a profile with no pod up is said so.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{Admin, Audit, Bundles, FakePod, Fleet, Identity}
  alias Troupe.Plane.Admin.API
  alias Troupe.Plane.Control.{Connections, Listener}

  @moduletag timeout: 60_000

  @steps [
    %{"name" => "credential", "outcome" => "ok", "detail" => %{"mode" => "profile"}},
    %{
      "name" => "connection",
      "outcome" => "ok",
      "detail" => %{"url" => "https://crm.example.test/mcp"}
    },
    %{"name" => "discovery", "outcome" => "ok", "detail" => %{"tools" => []}},
    %{"name" => "call", "outcome" => "ok", "detail" => %{}}
  ]

  setup do
    start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
    start_supervised!(Connections)
    start_supervised!({Listener, port: 0, verify: &FakePod.verify/1})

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

    {:ok, _} =
      Bundles.publish(
        "stable",
        %{
          "schema" => 1,
          "mcp_servers" => [
            %{
              "name" => "crm",
              "url" => "https://crm.example.test/mcp",
              "credential_ref" => "CRM"
            },
            %{
              "name" => "mine",
              "url" => "https://mine.example.test/mcp",
              "credential_mode" => "person"
            }
          ]
        },
        announce: false
      )

    {:ok, _} = Fleet.put_profile(%{name: "dev", config_bundle_channel: "stable", replicas: 1})

    %{root: root, lead: Admin.actor_for(lead)}
  end

  defp enrol(answer) do
    FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0",
      answers: %{"mcp.probe" => answer}
    )
  end

  defp call(params, actor), do: API.call("admin.mcp.call", params, actor)

  defp audited do
    [row] = mcp_rows()
    row
  end

  defp mcp_rows, do: [kind: "profile"] |> Audit.list() |> Enum.filter(&(&1.action == "mcp.call"))

  test "the call is made on a pod of the profile, with the host's egress word added", context do
    enrol(%{
      "server" => "crm",
      "steps" => @steps,
      "stopped_at" => nil,
      "result" => %{"content" => []}
    })

    params = %{
      "profile" => "dev",
      "server" => "crm",
      "tool" => "whoami",
      "arguments" => %{"q" => 1}
    }

    assert {:ok, answer} = call(params, context.root)

    assert_receive {:pushed, "mcp.probe", pushed}

    assert pushed == %{
             "server" => "crm",
             "tool" => "whoami",
             "arguments" => %{"q" => 1},
             "write" => false
           }

    assert answer.outcome == "ok"
    assert answer.pod == "troupe-w-dev-0"
    assert answer.mode == "profile"
    assert answer.result == %{"content" => []}
    connection = Enum.find(answer.steps, &(&1["name"] == "connection"))
    assert connection["detail"]["egress"] == %{"host" => "crm.example.test", "allowed" => true}

    # Who, which profile, server and tool, and how it went: never the arguments or the answer.
    row = audited()
    assert row.actor == "root@example.test"
    assert row.subject_id == "dev"

    assert row.detail == %{
             "server" => "crm",
             "tool" => "whoami",
             "outcome" => "ok",
             "stopped_at" => nil,
             "pod" => "troupe-w-dev-0"
           }
  end

  test "a host the cluster policy has since refused is said on the connection step", context do
    enrol(%{"steps" => @steps, "stopped_at" => nil})
    Application.put_env(:troupe_plane, :egress_allowed, fn _host -> false end)

    assert {:ok, answer} = call(%{"profile" => "dev", "server" => "crm"}, context.root)
    connection = Enum.find(answer.steps, &(&1["name"] == "connection"))
    assert connection["detail"]["egress"] == %{"host" => "crm.example.test", "allowed" => false}
  end

  test "a write tool is called only with its name typed back", context do
    enrol(%{"steps" => @steps, "stopped_at" => "call", "confirm" => "wipe"})

    assert {:ok, answer} =
             call(%{"profile" => "dev", "server" => "crm", "tool" => "wipe"}, context.root)

    assert_receive {:pushed, "mcp.probe", %{"write" => false}}
    assert answer.outcome == "confirm"
    assert answer.confirm == "wipe"

    assert {:ok, _} =
             call(
               %{"profile" => "dev", "server" => "crm", "tool" => "wipe", "confirm" => "wipe"},
               context.root
             )

    assert_receive {:pushed, "mcp.probe", %{"write" => true}}

    # A name other than the tool's is no confirmation.
    assert {:ok, _} =
             call(
               %{"profile" => "dev", "server" => "crm", "tool" => "wipe", "confirm" => "crm"},
               context.root
             )

    assert_receive {:pushed, "mcp.probe", %{"write" => false}}
  end

  test "a failure stops where the pod said, and the audit says where", context do
    failed = [
      %{"name" => "credential", "outcome" => "failed", "detail" => %{"error" => "no token"}}
    ]

    enrol(%{"steps" => failed, "stopped_at" => "credential"})

    assert {:ok, answer} =
             call(%{"profile" => "dev", "server" => "crm", "tool" => "whoami"}, context.root)

    assert answer.outcome == "failed"
    assert answer.stopped_at == "credential"
    assert audited().detail["outcome"] == "failed"
    assert audited().detail["stopped_at"] == "credential"
  end

  test "a person-mode server is explained and nothing is pushed", context do
    enrol(%{"steps" => @steps})

    assert {:ok, answer} =
             call(%{"profile" => "dev", "server" => "mine", "tool" => "whoami"}, context.root)

    assert answer.outcome == "person"
    assert [%{"name" => "credential", "outcome" => "skipped", "detail" => detail}] = answer.steps
    assert detail["reason"] =~ "the plane holds nobody's"
    refute_receive {:pushed, "mcp.probe", _params}, 200
    assert audited().detail["outcome"] == "person"
  end

  test "a profile with no pod up is said so, with what to do", context do
    assert {:ok, answer} =
             call(%{"profile" => "dev", "server" => "crm", "tool" => "whoami"}, context.root)

    assert answer.outcome == "no_pod"
    assert answer.reason =~ "no pod of dev is up"
    assert answer.steps == []
    assert audited().detail["outcome"] == "no_pod"
  end

  test "a pod's refusal is the answer's reason", context do
    FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0",
      refuse: %{
        "mcp.probe" => %{
          "code" => -32_004,
          "message" => "not_found",
          "data" => %{"reason" => "this pod loads no MCP server named crm"}
        }
      }
    )

    assert {:ok, answer} =
             call(%{"profile" => "dev", "server" => "crm", "tool" => "whoami"}, context.root)

    assert answer.outcome == "not_called"
    assert answer.reason =~ "this pod loads no MCP server named crm"
  end

  test "a server the profile does not load, or a profile that is not one, is not found",
       context do
    assert {:error, %{message: "not_found", data: data}} =
             call(%{"profile" => "dev", "server" => "wiki"}, context.root)

    assert data.servers == ["crm", "mine"]

    assert {:error, %{message: "not_found"}} =
             call(%{"profile" => "ops", "server" => "crm"}, context.root)

    assert mcp_rows() == []
  end

  test "arguments that are not an object are refused", context do
    assert {:error, %{message: "invalid_params", data: %{field: "arguments"}}} =
             call(
               %{"profile" => "dev", "server" => "crm", "tool" => "x", "arguments" => [1]},
               context.root
             )
  end

  test "a platform admin's alone: a team admin of a team granted the profile is refused",
       context do
    enrol(%{"steps" => @steps})

    assert {:error, %{message: "forbidden", data: %{required_role: "platform_admin"}}} =
             call(%{"profile" => "dev", "server" => "crm", "tool" => "whoami"}, context.lead)

    refute_receive {:pushed, "mcp.probe", _params}, 200
    assert mcp_rows() == []
  end
end
