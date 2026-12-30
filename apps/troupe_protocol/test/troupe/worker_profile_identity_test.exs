defmodule Troupe.WorkerProfileIdentityTest do
  @moduledoc """
  A profile's own identity at the MCP servers its bundle calls with client credentials
  (Decision 747), as the operator, the plane and the worker all read it: one parser, one
  list of what is wrong, and the token endpoints counted as egress.
  """

  use ExUnit.Case, async: true

  alias Troupe.MCP.Server
  alias Troupe.WorkerProfile
  alias Troupe.WorkerProfile.MCPIdentity

  @thumbprint "u9Y2ZbqDkFCLWHVUkWNrN7aQHqVZFEO3hxTXrpXDAjg"

  defp resource(spec) do
    %{"metadata" => %{"name" => "dev"}, "spec" => Map.put(spec, "image", %{"repository" => "w"})}
  end

  defp identity(overrides \\ %{}) do
    Map.merge(
      %{
        "server" => "jira",
        "clientId" => "00000000-0000-0000-0000-000000000001",
        "scope" => "api://jira/.default",
        "tokenUrl" => "https://login.example.com/tenant/oauth2/v2.0/token",
        "transitKey" => "troupe-w-dev.jira",
        "certificateThumbprint" => @thumbprint
      },
      overrides
    )
  end

  defp marked,
    do: %{
      "name" => "jira",
      "url" => "https://mcp.example.com/mcp",
      "credentialMode" => "client_credentials"
    }

  test "llm.maxEffort is read, and a word outside the list is not" do
    read = fn effort ->
      WorkerProfile.from_resource(resource(%{"llm" => %{"maxEffort" => effort}})).llm_max_effort
    end

    assert read.("medium") == "medium"
    assert read.("enormous") == nil
    assert read.(8000) == nil
  end

  test "is read from mcpIdentities, with RS256 and the latest key version by default" do
    profile = WorkerProfile.from_resource(resource(%{"mcpIdentities" => [identity()]}))

    assert [
             %MCPIdentity{
               server: "jira",
               client_id: "00000000-0000-0000-0000-000000000001",
               scope: "api://jira/.default",
               transit_key: "troupe-w-dev.jira",
               key_version: nil,
               thumbprint: @thumbprint,
               algorithm: "RS256"
             }
           ] = profile.mcp_identities

    # And back into the resource's spelling, which is what the pod's file holds.
    assert MCPIdentity.to_spec(hd(profile.mcp_identities)) ==
             Map.put(identity(), "algorithm", "RS256")
  end

  # An identity provider that keys the system by one subject while each server is its own
  # client there (Authentik) is given the subject; one without it vouches as its client.
  test "a subject is the assertion's iss and sub, and the client is when there is none" do
    with_subject = identity(%{"clientId" => "client-for-jira", "subject" => "sys-dev"})
    profile = WorkerProfile.from_resource(resource(%{"mcpIdentities" => [with_subject]}))

    assert [%MCPIdentity{subject: "sys-dev", client_id: "client-for-jira"} = parsed] =
             profile.mcp_identities

    assert MCPIdentity.subject(parsed) == "sys-dev"
    assert MCPIdentity.problems(parsed) == []
    assert MCPIdentity.to_spec(parsed) == Map.put(with_subject, "algorithm", "RS256")
    assert parsed |> MCPIdentity.to_spec() |> MCPIdentity.from_spec() == parsed

    without = MCPIdentity.from_spec(identity())
    assert without.subject == nil
    assert MCPIdentity.subject(without) == "00000000-0000-0000-0000-000000000001"
    refute Map.has_key?(MCPIdentity.to_spec(without), "subject")
  end

  test "a subject that is empty, not a string or longer than 255 bytes is a problem" do
    for subject <- ["", 7, String.duplicate("s", 256), String.duplicate("å", 128)] do
      problems = MCPIdentity.problems(MCPIdentity.from_spec(identity(%{"subject" => subject})))
      assert problems == ["mcp server jira: subject is not a name of 1 to 255 bytes"]
    end

    assert [] =
             MCPIdentity.problems(
               MCPIdentity.from_spec(identity(%{"subject" => String.duplicate("s", 255)}))
             )
  end

  test "takes a thumbprint as openssl prints it and keeps it as x5t#S256 carries it" do
    hex =
      @thumbprint
      |> Base.url_decode64!(padding: false)
      |> Base.encode16()
      |> String.graphemes()
      |> Enum.chunk_every(2)
      |> Enum.map_join(":", &Enum.join/1)

    assert MCPIdentity.thumbprint(hex) == @thumbprint
    assert MCPIdentity.thumbprint(String.downcase(String.replace(hex, ":", ""))) == @thumbprint
  end

  test "a server marked client_credentials with no identity is a problem, and a complete one is none" do
    without = WorkerProfile.from_resource(resource(%{"mcpServers" => [marked()]}))
    assert [problem] = WorkerProfile.identity_problems(without)
    assert problem =~ "mcp server jira is called with client credentials"

    with_one =
      WorkerProfile.from_resource(
        resource(%{"mcpServers" => [marked()], "mcpIdentities" => [identity()]})
      )

    assert WorkerProfile.identity_problems(with_one) == []
  end

  test "actingFor is read off a server, and said to be a problem where it names nobody" do
    told = Map.put(marked(), "actingFor", true)

    profile =
      WorkerProfile.from_resource(
        resource(%{"mcpServers" => [told], "mcpIdentities" => [identity()]})
      )

    assert [%{acting_for: true}] = profile.mcp_servers
    assert WorkerProfile.identity_problems(profile) == []

    elsewhere = %{
      "name" => "notes",
      "url" => "https://notes.example.net/mcp",
      "actingFor" => true
    }

    assert [problem] =
             resource(%{"mcpServers" => [elsewhere]})
             |> WorkerProfile.from_resource()
             |> WorkerProfile.identity_problems()

    assert problem =~
             "mcp server notes says actingFor, which needs credentialMode client_credentials"
  end

  test "an identity without its client or its key, or with a broken field, says which" do
    broken =
      identity(%{
        "clientId" => nil,
        "transitKey" => "",
        "certificateThumbprint" => "not-a-thumbprint",
        "algorithm" => "HS256",
        "keyVersion" => 0,
        "tokenUrl" => "http://login.example.com/token"
      })

    problems =
      resource(%{"mcpServers" => [marked()], "mcpIdentities" => [broken]})
      |> WorkerProfile.from_resource()
      |> WorkerProfile.identity_problems()
      |> Enum.join("\n")

    assert problems =~ "no clientId"
    assert problems =~ "no transitKey"
    assert problems =~ "certificateThumbprint is not a SHA-256 thumbprint"
    assert problems =~ ~s(algorithm "HS256" is not RS256 or PS256)
    assert problems =~ "keyVersion is not a version number"
    assert problems =~ "tokenUrl is not an https URL"
  end

  test "a token endpoint is egress the policy has to allow" do
    profile = WorkerProfile.from_resource(resource(%{"mcpIdentities" => [identity()]}))
    assert "login.example.com" in WorkerProfile.egress_destinations(profile)
  end

  test "a server called with client credentials resolves no credential of its own" do
    System.put_env("TROUPE_TEST_IDENTITY_TOKEN", "would-be-a-static-token")
    on_exit(fn -> System.delete_env("TROUPE_TEST_IDENTITY_TOKEN") end)

    server =
      Server.from_config(%{
        "name" => "jira",
        "url" => "https://mcp.example.com/mcp",
        "credential_mode" => "client_credentials",
        "credential_ref" => "TROUPE_TEST_IDENTITY_TOKEN"
      })

    assert server.credential_mode == :client_credentials
    assert server.credential == nil
    assert Server.headers(server) == []
  end
end
