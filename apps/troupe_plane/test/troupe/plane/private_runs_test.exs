defmodule Troupe.Plane.PrivateRunsTest do
  @moduledoc """
  A run that may use its owner's connections is that person's alone: nobody else sees it,
  nothing shares it, and what comes of it (a rerun, a spawn, a fork, a new artifact) stays
  theirs. A team administrator included.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{
    Artifacts,
    Bundles,
    Fleet,
    Harness,
    Identity,
    Sessions,
    Triggers
  }

  alias Troupe.Plane.PersonAuth
  alias Troupe.Plane.Triggers.Run

  setup do
    start_supervised!(Troupe.Plane.Singleton)

    {:ok, _} =
      Fleet.put_profile(%{
        name: "dev",
        config_bundle_channel: "stable",
        replicas: 1,
        sessions_per_pod: 5
      })

    {:ok, _} =
      Bundles.publish(
        "stable",
        %{
          "schema" => 1,
          "mcp_servers" => [
            %{
              "name" => "mail",
              "url" => "https://mail.example.com/mcp",
              "credential_mode" => "person"
            }
          ]
        },
        announce: false
      )

    team = team_with_grant("eng", "dev", name: "eng")

    cy =
      person("mine-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}@example.test", [
        "eng"
      ])

    lead = person("lead@example.test", ["eng"])
    {:ok, _} = Identity.add_team_admin(team, lead.subject, "root")

    %{team: team, cy: cy, lead: lead}
  end

  test "the run is private to the owner, who alone is let in", context do
    %{cy: cy, lead: lead} = context
    session = run!(context)

    assert session.private_to == cy.subject
    assert session.visibility == "private"
    assert Sessions.role_for(cy, session) == :control
    assert Sessions.role_for(lead, session) == nil
    assert session.id in Enum.map(Sessions.visible_to(cy), & &1.id)
    refute session.id in Enum.map(Sessions.visible_to(lead), & &1.id)

    assert {:ok, %{"owner_only" => true}} = call("session.get", %{"session_id" => session.id}, cy)
    assert {:ok, %{"triggers" => [%{"private_runs" => true}]}} = call("trigger.own.list", %{}, cy)
  end

  test "nothing shares it, and a team administrator cannot let themselves in", context do
    %{cy: cy, lead: lead} = context
    session = run!(context)

    assert_refused(
      call(
        "session.grant",
        %{"session_id" => session.id, "subject" => lead.subject, "role" => "viewer"},
        lead
      ),
      "not_found"
    )

    for {method, params} <- [
          {"session.grant", %{"subject" => lead.subject, "role" => "viewer"}},
          {"session.share", %{"role" => "viewer", "expires_in_seconds" => 60}}
        ] do
      assert {:error, _refused} =
               call(method, Map.put(params, "session_id", session.id), cy)
    end

    assert Sessions.role_for(lead, Sessions.get(session.id)) == nil
  end

  test "a spawn of it stays the owner's, and it is not imported out", context do
    %{cy: cy} = context
    session = run!(context)

    {:ok, %{"session_id" => child}} =
      call("session.spawn", %{"parent" => session.id, "prompt" => "Go on."}, cy)

    assert Sessions.get(child).private_to == cy.subject

    assert {:error, _refused} =
             call("session.fork", %{"session_id" => session.id, "reason" => "import"}, cy)
  end

  test "a trigger with no connections runs as before", context do
    {:ok, _} = own_put(context.cy, %{"connections" => []})
    session = fire!(context)

    assert session.private_to == nil
  end

  test "a new artifact handed to the person is theirs, and no team's", context do
    %{cy: cy} = context
    session = run!(context)
    principal = Identity.get_user(session.owner_subject)

    {:ok, published} =
      Artifacts.publish(
        principal,
        %{
          "title" => "Mail",
          "kind" => "html",
          "visibility" => "private",
          "teams" => [],
          "files" => [
            %{"path" => "index.html", "bytes" => Base.encode64("<!doctype html><p>hi</p>")}
          ]
        },
        session: session
      )

    assert :ok = Artifacts.hand_to(published["id"], cy, principal.subject)
    assert {:ok, artifact} = Artifacts.visible(published["id"], cy, false)
    assert artifact.owner_id == cy.id

    assert {:error, _} = Artifacts.visible(published["id"], context.lead, false)
    assert {:ok, _} = Artifacts.visible(published["id"], principal, false)
  end

  # -- helpers ----------------------------------------------------------------

  defp run!(context) do
    {:ok, _} = own_put(context.cy, %{"connections" => ["mail"]})
    fire!(context)
  end

  defp own_put(user, params) do
    connected!(user)

    call(
      "trigger.own.put",
      Map.merge(
        %{
          "team" => "eng",
          "name" => "mine",
          "profile" => "dev",
          "cron" => "0 7 * * *",
          "prompt" => "Read my mail.",
          "budget_micros" => 1_000_000
        },
        params
      ),
      user
    )
  end

  defp fire!(%{team: team}) do
    {:ok, %{run: run}} =
      Triggers.fire(
        Triggers.get(team, "mine"),
        "schedule",
        "k-#{System.unique_integer([:positive])}",
        %{},
        "test"
      )

    Sessions.get(Repo.get!(Run, run.id).session_id)
  end

  defp connected!(user) do
    unless PersonAuth.reachable?(), do: flunk("no OpenBao; run scripts/dev-up")
    name = URI.encode(Identity.User.kms_name(user), &URI.char_unreserved?/1)

    :ok =
      PersonAuth.put("/v1/secret/data/troupe/people/#{name}/mcp/mail", %{
        "data" => %{"value" => "token"}
      })
  end

  defp call(method, params, user),
    do: Harness.call(method, params, %{user: user, platform_admin?: false})

  defp assert_refused({:error, %{message: message}}, said), do: assert(message == said)
end
