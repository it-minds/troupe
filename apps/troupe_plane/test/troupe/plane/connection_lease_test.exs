defmodule Troupe.Plane.ConnectionLeaseTest do
  @moduledoc """
  `connection.lease`: what a run of a person's own trigger is lent, and everything that
  stops it. Each refusal is the plane's from its own rows, and holds from the next lease.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{Audit, Bundles, Fleet, Harness, Identity, Sessions, Triggers}
  alias Troupe.Plane.Connections.Lease
  alias Troupe.Plane.PersonAuth
  alias Troupe.Plane.Triggers.Run

  setup do
    start_supervised!(Troupe.Plane.Singleton)

    {:ok, _} =
      Fleet.put_profile(%{
        name: "dev",
        config_bundle_channel: "stable",
        replicas: 1,
        sessions_per_pod: 2
      })

    publish("https://mail.example.com/mcp")
    team = team_with_grant("eng", "dev", name: "eng")

    cy =
      person("lease-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}@example.test", [
        "eng"
      ])

    %{team: team, cy: cy}
  end

  test "a run is lent the slot its owner said yes to, on the owner's behalf", context do
    %{cy: cy} = context
    {session, run} = run!(context, ["mail"])

    assert {:ok, lease} = Lease.issue(session, "mail", "call", "worker:pod-0")
    assert lease["host"] == "mail.example.com"
    assert is_binary(lease["assertion"])

    assert lease["key_manager"] == %{
             "name" => Identity.User.kms_name(cy),
             "slot" => "mail",
             "role" => "troupe-lease"
           }

    assert [%{actor: "worker:pod-0", on_behalf_of: on_behalf_of, detail: detail}] =
             audited("connection.lease")

    assert on_behalf_of == cy.subject
    assert %{"run" => run_id, "use" => "call", "trigger" => "eng/morning"} = detail
    assert run_id == run.id
  end

  test "a session that is not the run's own is lent nothing", context do
    {session, run} = run!(context, ["mail"])

    spawned = %{session | run_id: nil}
    assert_refused(Lease.issue(spawned, "mail", "call", "worker:pod-0"), "not a trigger's run")

    other = %{session | id: "s-other", run_id: run.id}
    assert_refused(Lease.issue(other, "mail", "call", "worker:pod-0"), "not a trigger's run")
  end

  test "a server the run's version does not name is not lent", context do
    {session, _run} = run!(context, ["mail"])

    assert_refused(
      Lease.issue(session, "calendar", "call", "worker:pod-0"),
      "does not name calendar"
    )
  end

  test "a yes taken back ends the next lease", context do
    {session, _run} = run!(context, ["mail"])
    assert {:ok, _} = Lease.issue(session, "mail", "call", "worker:pod-0")

    {:ok, _} =
      own_put(context.cy, %{"team" => "eng", "name" => "morning", "connections" => []})

    assert_refused(Lease.issue(session, "mail", "call", "worker:pod-0"), "nobody has said yes")
  end

  test "a trigger somebody else edited is a version nobody said yes to", context do
    {session, _run} = run!(context, ["mail"])

    {:ok, _} =
      Triggers.put(
        context.team,
        %{"name" => "morning", "prompt_template" => "Send it all."},
        "lead@example.test"
      )

    # The run in hand is of the version said yes to, and holds while the yes does.
    assert {:ok, _} = Lease.issue(session, "mail", "call", "worker:pod-0")

    # The next run is of the new version.
    {next, _run} = fire!(context)
    assert_refused(Lease.issue(next, "mail", "call", "worker:pod-0"), "nobody has said yes")
  end

  test "a server that moved to another host is not the one the yes was said to", context do
    {session, _run} = run!(context, ["mail"])
    publish("https://elsewhere.example.net/mcp")

    assert_refused(Lease.issue(session, "mail", "call", "worker:pod-0"), "not the server")
  end

  test "a person who is no longer active lends nothing", context do
    {session, _run} = run!(context, ["mail"])
    Repo.update!(Ecto.Changeset.change(context.cy, active: false))

    assert_refused(Lease.issue(session, "mail", "call", "worker:pod-0"), "not active")
  end

  # -- helpers ----------------------------------------------------------------

  defp publish(mail_url) do
    {:ok, _} =
      Bundles.publish(
        "stable",
        %{
          "schema" => 1,
          "mcp_servers" => [
            %{"name" => "mail", "url" => mail_url, "credential_mode" => "person"},
            %{
              "name" => "calendar",
              "url" => "https://cal.example.com/mcp",
              "credential_mode" => "person"
            }
          ]
        },
        announce: false
      )
  end

  # An own trigger with a yes to `servers`, and one run of it.
  defp run!(context, servers) do
    connected!(context.cy, "mail")

    {:ok, _} =
      own_put(context.cy, %{
        "team" => "eng",
        "name" => "morning",
        "profile" => "dev",
        "cron" => "0 7 * * *",
        "prompt" => "Read my mail.",
        "budget_micros" => 1_000_000,
        "connections" => servers
      })

    fire!(context)
  end

  defp fire!(%{team: team}) do
    trigger = Triggers.get(team, "morning")

    {:ok, %{run: run}} =
      Triggers.fire(trigger, "schedule", "k-#{System.unique_integer([:positive])}", %{}, "test")

    run = Repo.get!(Run, run.id)
    {Sessions.get(run.session_id), run}
  end

  defp connected!(user, slot) do
    unless PersonAuth.reachable?(), do: flunk("no OpenBao; run scripts/dev-up")

    name = URI.encode(Identity.User.kms_name(user), &URI.char_unreserved?/1)

    :ok =
      PersonAuth.put("/v1/secret/data/troupe/people/#{name}/mcp/#{slot}", %{
        "data" => %{"value" => "token"}
      })
  end

  defp own_put(user, params),
    do: Harness.call("trigger.own.put", params, %{user: user, platform_admin?: false})

  defp assert_refused(answer, said) do
    assert {:error, %{message: "forbidden", data: %{reason: reason}}} = answer
    assert reason =~ said
  end

  defp audited(action) do
    Repo.all(Audit.Event) |> Enum.filter(&(&1.action == action))
  end
end
