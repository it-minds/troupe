defmodule Troupe.Plane.ActingForTest do
  @moduledoc """
  The assertion that tells an MCP server who a system's call is for, signed by a real
  OpenBao transit engine and checked as a server checks it: against the plane's published
  JWKS, with its issuer, its audience and the claims the server reads. Who is named is read
  off the plane's rows for each case: the turn's person, a session's owner, an own
  trigger's owner, a team trigger's team, and nobody for a repository trigger.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{
    ActingFor,
    Audit,
    Fleet,
    Identity,
    Principals,
    Proposals,
    Sessions,
    Tokens,
    Triggers
  }

  alias Troupe.Plane.Triggers.Run
  alias Troupe.Protocol.Token

  @moduletag timeout: 60_000

  @issuer "https://troupe.example.net"
  @url "https://chat.example.net/mcp"

  setup_all do
    if match?({:ok, _}, Tokens.jwks()) do
      :ok
    else
      IO.puts(:stderr, "\nSKIPPED: no OpenBao. Bring one up with `scripts/dev-up`.\n")
      {:ok, skip: true}
    end
  end

  setup context do
    if context[:skip], do: flunk("no OpenBao; see the message from setup_all")

    {:ok, _} =
      Fleet.put_profile(%{
        name: "dev",
        replicas: 1,
        spec: %{
          "mcpServers" => [
            %{
              "name" => "chat",
              "url" => @url,
              "credentialMode" => "client_credentials",
              "actingFor" => true
            },
            %{
              "name" => "quiet",
              "url" => "https://quiet.example.net/mcp",
              "credentialMode" => "client_credentials"
            },
            %{
              "name" => "shared",
              "url" => "https://shared.example.net/mcp",
              "credentialRef" => "SHARED"
            }
          ],
          "mcpIdentities" => [
            %{
              "server" => "chat",
              "clientId" => "chat-client",
              "subject" => "sys-dev",
              "transitKey" => "troupe-w-dev.chat",
              "certificateThumbprint" => "u9Y2ZbqDkFCLWHVUkWNrN7aQHqVZFEO3hxTXrpXDAjg"
            }
          ]
        }
      })

    team = team_with_grant("eng-group", "dev", name: "eng")
    {:ok, other} = Identity.upsert_group(%{external_id: "eng-oncall", display_name: "eng-oncall"})
    {:ok, _} = Identity.link_group(team, other, "root")

    ada = person("idp|ada", ["eng-group", "chat-readers"])

    {:ok, ada} =
      Identity.upsert_user(%{subject: ada.subject, user_name: "ada.l", email: "ada@example.net"})

    %{team: team, ada: ada}
  end

  describe "a person's session" do
    test "names its owner when no person is said, and the assertion is one a server takes",
         %{team: team, ada: ada} do
      session = session!("s-own", ada.subject, team)

      assert {:ok, %{"assertion" => jwt, "expires_at" => exp, "names" => names}} =
               ActingFor.issue(session, "chat", nil, "worker:pod-0", issuer: @issuer)

      {:ok, jwks} = Tokens.jwks()
      assert {:ok, claims} = Token.verify(jwt, jwks, audience: @url)

      assert claims["iss"] == @issuer
      assert claims["aud"] == @url
      assert claims["act"] == "sys-dev"
      assert claims["sub"] == "idp|ada"
      assert claims["email"] == "ada@example.net"
      assert claims["preferred_username"] == "ada.l"
      assert claims["groups"] == ["chat-readers", "eng-group"]
      assert claims["src"] == %{"kind" => "session"}
      assert claims["exp"] - claims["iat"] == 600
      assert claims["exp"] == exp
      assert names["sub"] == "idp|ada"

      # Signed with the plane's key, named in the header and published with every version.
      %{"alg" => "ES256", "kid" => kid} = header_of(jwt)
      assert kid in Enum.map(jwks["keys"], & &1["kid"])

      # Audited with whom it names, never the assertion.
      assert [event] = Audit.list(action: "mcp.acting_for")
      assert event.subject_id == "chat"
      assert event.on_behalf_of == "idp|ada"
      assert event.detail["names"]["sub"] == "idp|ada"
      refute inspect(event.detail) =~ jwt
    end

    test "names the person whose input started the turn, where they may steer it",
         %{team: team, ada: ada} do
      bo = person("idp|bo", ["eng-group"])
      cy = person("idp|cy", ["eng-group"])
      session = session!("s-shared", ada.subject, team)
      {:ok, _} = Sessions.grant_access(session.id, bo.subject, "collaborator", ada.subject)
      {:ok, _} = Sessions.grant_access(session.id, cy.subject, "viewer", ada.subject)

      assert {:ok, {:person, %{subject: "idp|bo"}, _src}} = ActingFor.named(session, "idp|bo")

      # A viewer, a stranger and a principal are not taken from a pod: the owner is named.
      for said <- ["idp|cy", "idp|nobody", "svc:eng/robot"] do
        assert {:ok, {:person, %{subject: "idp|ada"}, _src}} = ActingFor.named(session, said)
      end
    end

    test "is refused for a deactivated person, and the call with it", %{team: team, ada: ada} do
      session = session!("s-gone", ada.subject, team)
      {:ok, _} = Identity.upsert_user(%{subject: ada.subject, active: false})

      assert {:error, error} =
               ActingFor.issue(session, "chat", nil, "worker:pod-0", issuer: @issuer)

      assert error.message == "forbidden"
      assert error.data.reason =~ "deactivated"
    end

    test "names nobody for a session a service principal owns", %{team: team} do
      session = session!("s-svc", "svc:eng/robot", team)

      assert {:ok, %{"none" => _reason}} =
               ActingFor.issue(session, "chat", nil, "worker:pod-0", issuer: @issuer)
    end
  end

  describe "a trigger's run" do
    test "an own trigger's names its owner", %{team: team, ada: ada} do
      principal = own_principal(team, ada)
      trigger = trigger!(team, "weekly", principal.subject, schedule())
      session = run!(trigger, "s-weekly", principal.subject, team)

      assert {:ok, {:person, %{subject: "idp|ada"}, src}} = ActingFor.named(session, nil)
      assert src == %{"kind" => "trigger", "name" => "weekly"}
    end

    test "a team trigger's names the team's groups and no person", %{team: team} do
      {:ok, robot, _secret} = principal!(team, %{name: "nightly", profiles: ["dev"]})
      trigger = trigger!(team, "nightly", robot.subject, schedule())
      session = run!(trigger, "s-nightly", robot.subject, team)

      assert {:ok, %{"assertion" => jwt}} =
               ActingFor.issue(session, "chat", nil, "worker:pod-0", issuer: @issuer)

      claims = payload_of(jwt)
      assert Enum.sort(claims["groups"]) == ["eng-group", "eng-oncall"]
      refute Map.has_key?(claims, "sub")
      refute Map.has_key?(claims, "email")
      assert claims["src"] == %{"kind" => "trigger", "name" => "nightly"}
      assert [event] = Audit.list(action: "mcp.acting_for")
      assert event.on_behalf_of == "team:eng"
    end

    test "a repository trigger's names nobody", %{team: team} do
      {:ok, robot, _secret} = principal!(team, %{name: "fixer", profiles: ["dev"]})

      source = %{
        "kind" => "webhook",
        "provider" => "github",
        "repository" => "example/service",
        "label" => "fix-me"
      }

      trigger = trigger!(team, "fixer", robot.subject, source)
      session = run!(trigger, "s-fix", robot.subject, team)

      assert {:ok, %{"none" => _reason}} =
               ActingFor.issue(session, "chat", nil, "worker:pod-0", issuer: @issuer)

      assert Audit.list(action: "mcp.acting_for") == []
    end
  end

  describe "the server" do
    test "is told nobody unless the profile marks it and calls it as itself",
         %{team: team, ada: ada} do
      session = session!("s-servers", ada.subject, team)

      assert {:error, %{message: "forbidden"}} =
               ActingFor.issue(session, "quiet", nil, "worker:pod-0", issuer: @issuer)

      assert {:error, %{message: "forbidden"}} =
               ActingFor.issue(session, "shared", nil, "worker:pod-0", issuer: @issuer)

      assert {:error, %{message: "not_found"}} =
               ActingFor.issue(session, "elsewhere", nil, "worker:pod-0", issuer: @issuer)
    end

    test "with no issuer, nothing is signed", %{team: team, ada: ada} do
      session = session!("s-no-issuer", ada.subject, team)

      assert {:error, %{message: "unavailable"}} =
               ActingFor.issue(session, "chat", nil, "worker:pod-0", issuer: nil)
    end
  end

  defp session!(id, owner, team) do
    {:ok, session} =
      Sessions.create(%{id: id, owner_subject: owner, profile: "dev", team_id: team.id})

    session
  end

  defp schedule, do: %{"kind" => "schedule", "cron" => "0 6 * * 1", "tz" => "UTC"}

  defp own_principal(team, user) do
    subject = Proposals.own_subject(team.name, user.subject)

    {:ok, principal, _secret} =
      Principals.create(
        team,
        %{
          "name" => String.replace_prefix(subject, "svc:#{team.name}/", ""),
          "profiles" => ["dev"],
          "sponsor" => user.subject
        },
        user.subject
      )

    principal
  end

  defp trigger!(team, name, principal, source) do
    {:ok, trigger} =
      Triggers.put(
        team,
        %{"name" => name, "principal" => principal, "profile" => "dev", "source" => source},
        "root"
      )

    trigger
  end

  defp run!(trigger, session_id, owner, team) do
    {:ok, revision} = Triggers.revise(trigger)

    {:ok, session} =
      Sessions.create(%{
        id: session_id,
        owner_subject: owner,
        profile: "dev",
        team_id: team.id,
        origin: %{"kind" => "trigger", "trigger" => trigger.name}
      })

    {:ok, _} =
      Repo.insert(%Run{
        trigger_id: trigger.id,
        revision_id: revision.id,
        idempotency_key: "k-#{session_id}",
        source: "schedule",
        state: "created",
        session_id: session_id,
        fired_by: "scheduler",
        fired_at: DateTime.utc_now()
      })

    session
  end

  defp header_of(jwt), do: jwt |> String.split(".") |> hd() |> decode()
  defp payload_of(jwt), do: jwt |> String.split(".") |> Enum.at(1) |> decode()
  defp decode(segment), do: segment |> Base.url_decode64!(padding: false) |> Jason.decode!()
end
