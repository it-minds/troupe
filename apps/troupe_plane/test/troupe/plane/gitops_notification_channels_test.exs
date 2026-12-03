defmodule Troupe.Plane.GitopsNotificationChannelsTest do
  @moduledoc """
  Webhook notification channels from a repository, in GitOps mode (#1346): a
  `NotificationChannel` resource holds a channel's team, preset or template and default,
  the plane's channel follows it, the admin API's writes of those are refused, and the URL
  and the signing key, which no repository holds, are still set through it.

  Against the development OpenBao's transit engine, which holds each channel's key.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{Admin, FakeCluster, Gitops, TransitHmac}
  alias Troupe.Plane.Gitops.NotificationChannels, as: GitopsChannels
  alias Troupe.Plane.Notifications.Instances

  @moduletag timeout: 60_000

  @flux "kustomize-controller"
  @root %{subject: "root@example.test", role: :platform_admin, teams: []}

  setup do
    unless bao_reachable?(), do: flunk("no OpenBao; bring it up with `scripts/dev-up`")

    Application.put_env(:troupe_plane, :provisioning_mode, :gitops)
    Application.put_env(:troupe_plane, :egress_allowed, fn _host -> true end)

    on_exit(fn ->
      for key <- ~w(provisioning_mode egress_allowed)a,
          do: Application.delete_env(:troupe_plane, key)
    end)

    FakeCluster.start()
    team_with_grant("engineering", "dev", name: "engineering", budget_micros: 0)
    :ok
  end

  defp manifest(spec, name \\ "eng-teams") do
    %{
      "apiVersion" => "troupe.dev/v1alpha1",
      "kind" => "NotificationChannel",
      "metadata" => %{"name" => name, "namespace" => FakeCluster.namespace()},
      "spec" => spec
    }
  end

  defp flux(manifest) do
    {:ok, applied} = FakeCluster.apply_as(@flux, manifest)
    applied
  end

  defp pass do
    {:ok, outcomes} = Gitops.sync(GitopsChannels)
    outcomes = Map.new(outcomes, &{&1.name, &1})

    for {name, %{state: :created}} <- outcomes, instance = Instances.get(name) do
      on_exit(fn -> TransitHmac.destroy(Instances.transit_name(instance)) end)
    end

    outcomes
  end

  test "a resource becomes a channel with no URL, which the admin API sets and nothing else" do
    flux(manifest(%{"team" => "engineering", "preset" => "teams", "defaultOn" => true}))

    assert %{"eng-teams" => %{state: :created, problem: "no_url", reasons: [reason]}} = pass()
    assert reason =~ "naming only the url"

    instance = Instances.get("eng-teams")
    assert instance.team.name == "engineering"
    assert instance.preset == "teams"
    assert instance.default_on
    assert instance.url == nil
    assert instance.key_version == 1

    # The URL, which no repository holds, is set here; anything else is a commit.
    assert {:ok, %{"channel" => %{"has_url" => true}}} =
             Admin.notification_channel_put(@root, %{
               "name" => "eng-teams",
               "url" => "https://hooks.example.test/workflows"
             })

    assert {:error, %{message: "managed_by_gitops", data: %{kind: "NotificationChannel"}}} =
             Admin.notification_channel_put(@root, %{"name" => "eng-teams", "preset" => "slack"})

    assert {:error, %{message: "managed_by_gitops"}} =
             Admin.notification_channel_put(@root, %{
               "name" => "made-here",
               "url" => "https://hooks.example.test/x"
             })

    assert {:error, %{message: "managed_by_gitops"}} =
             Admin.notification_channel_delete(@root, "eng-teams")

    # The key is the plane's, rotated here, answered once.
    assert {:ok, %{"secret" => "whsec_" <> _}} =
             Admin.notification_channel_key_rotate(@root, "eng-teams")

    # A changed resource changes the channel and keeps its URL; one that goes takes it away.
    flux(manifest(%{"team" => "engineering", "preset" => "slack"}))
    assert %{"eng-teams" => %{state: :changed, problem: nil}} = pass()

    assert %{preset: "slack", default_on: false, url: "https://hooks.example.test/workflows"} =
             Instances.get("eng-teams")

    FakeCluster.delete("NotificationChannel", "eng-teams")
    assert %{"eng-teams" => %{state: :removed}} = pass()
    assert Instances.get("eng-teams") == nil
  end

  test "a resource that holds a URL, a secret or a broken template is refused, saying why" do
    flux(manifest(%{"url" => "https://hooks.example.test/x", "secret" => "whsec_x"}, "leaky"))
    flux(manifest(%{"template" => ~s({"text": {{title}}})}, "broken"))

    outcomes = pass()
    assert %{state: :refused, reasons: leaky} = outcomes["leaky"]
    assert Enum.any?(leaky, &(&1 =~ "spec.url is not a field"))
    assert Enum.any?(leaky, &(&1 =~ "spec.secret is not a field"))

    assert %{state: :refused, reasons: [broken]} = outcomes["broken"]
    assert broken =~ "spec.template: {{title}} on line 1 stands outside a JSON string"

    assert Instances.list() == []
  end

  test "is exported as a manifest with neither its URL nor its key" do
    flux(manifest(%{"team" => "engineering"}))
    pass()

    Admin.notification_channel_put(@root, %{
      "name" => "eng-teams",
      "url" => "https://hooks.example.test/sekrit"
    })

    assert [%{path: "notification-channels/eng-teams.yaml", yaml: yaml}] =
             Gitops.export().notification_channels

    assert yaml =~ "kind: NotificationChannel"
    refute yaml =~ "sekrit"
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
