defmodule Troupe.Worker.BundlesTest do
  @moduledoc """
  Fetch, verify, materialise, remember.

  The plane is a function here: what these tests ask is what the worker does with a
  document once it has one, and the one thing that must never happen — a document
  whose hash is not the announced hash reaching disk — is a property of this module
  alone.
  """

  use ExUnit.Case, async: false

  alias Troupe.Protocol.Bundle
  alias Troupe.Worker.Bundles

  @document %{
    "schema" => 1,
    "agents" => [
      %{
        "name" => "reviewer",
        "definition" => "---\nmode: primary\nskills: [review-checklist]\n---\nYou review."
      }
    ],
    "skills" => [
      %{
        "name" => "review-checklist",
        "description" => "How we review",
        "files" => %{"SKILL.md" => "---\nname: review-checklist\n---\nCheck things."}
      }
    ],
    "mcp_servers" => [
      %{
        "name" => "jira",
        "url" => "https://mcp.jira.example/mcp",
        "tools" => ["get_issue", "comment"]
      }
    ]
  }

  setup do
    unique = System.unique_integer([:positive])
    state_dir = Path.join(System.tmp_dir!(), "troupe-bundles-#{unique}")
    File.mkdir_p!(state_dir)
    on_exit(fn -> File.rm_rf!(state_dir) end)

    %{state_dir: state_dir, hash: Bundle.hash(@document)}
  end

  test "an announcement is fetched, verified and written under the state directory", context do
    test = self()

    bundles =
      start(context,
        fetch: fn params ->
          send(test, {:fetched, params})
          {:ok, fetched(@document, context.hash, 3)}
        end
      )

    assert {:ok, applied} = Bundles.announce(bundles, announcement(context))
    assert_received {:fetched, %{"hash" => hash}}
    assert hash == context.hash

    assert applied.hash == context.hash
    assert applied.version == 3
    assert String.starts_with?(applied.dir, Path.join(context.state_dir, "bundles"))

    assert File.read!(Path.join(applied.dir, "agents/reviewer.md")) =~ "You review."
    manifest = Path.join(applied.dir, "skills/review-checklist/SKILL.md")
    assert File.read!(manifest) =~ "Check things."
    assert Jason.decode!(File.read!(Path.join(applied.dir, "bundle.json"))) == @document

    assert %{hash: ^hash, version: 3, channel: "stable"} = Bundles.current(bundles)
    assert Bundles.current_hash() == hash
    assert {:ok, dir} = Bundles.dir_for(bundles, 3)
    assert dir == applied.dir
    assert Bundles.dir_for(bundles, 2) == :error

    # Announced again, nothing is fetched again: the directory is named by hash.
    assert {:ok, _} = Bundles.announce(bundles, announcement(context))
    refute_received {:fetched, _}
  end

  # A profile that extends another, on a channel of its own, has the bundle the plane
  # composes from both channels, published on a channel of the profile's: to the pod it is
  # one more document, fetched by one hash, with the parent's entries and its own.
  test "a skill's asset is on the pod as bytes beside its SKILL.md", context do
    bytes = <<137, 80, 78, 71, 0, 255>>
    [skill] = @document["skills"]
    document = %{@document | "skills" => [Map.put(skill, "assets", %{"logo.png" => Base.encode64(bytes)})]}
    hash = Bundle.hash(document)
    bundles = start(context, fetch: fn _ -> {:ok, fetched(document, hash, 3)} end)

    assert {:ok, applied} = Bundles.announce(bundles, %{announcement(context) | "bundle_hash" => hash})
    assert File.read!(Path.join(applied.dir, "skills/review-checklist/logo.png")) == bytes
  end

  test "a profile's composed bundle is one document, loaded as any other", context do
    analyst = %{"name" => "analyst", "definition" => "---\nmode: primary\n---\nYou analyse."}
    warehouse = %{"name" => "warehouse", "url" => "https://warehouse.example/mcp"}

    composed =
      @document
      |> Map.update!("agents", &(&1 ++ [analyst]))
      |> Map.update!("mcp_servers", &(&1 ++ [warehouse]))
      |> Map.put("acp_agents", [])

    hash = Bundle.hash(composed)
    channel = "profile:data-team"

    bundles =
      start(context,
        fetch: fn %{"hash" => ^hash} ->
          {:ok, %{"content" => composed, "hash" => hash, "channel" => channel, "version" => 1}}
        end
      )

    announced = %{"channel" => channel, "version" => 1, "bundle_hash" => hash}
    assert {:ok, applied} = Bundles.announce(bundles, announced)

    assert File.read!(Path.join(applied.dir, "agents/reviewer.md")) =~ "You review."
    assert File.read!(Path.join(applied.dir, "agents/analyst.md")) =~ "You analyse."
    assert %{hash: ^hash, channel: ^channel} = Bundles.current(bundles)

    # A channel's own document may mark an entry as replacing its parent's; the flag is
    # the plane's to read, and a pod on that channel loads the document as it is.
    flagged =
      put_in(@document, ["mcp_servers"], [
        %{"name" => "jira", "url" => "https://other-jira.example/mcp", "override" => true}
      ])

    assert {:ok, _parsed} = Bundle.validate(flagged)
    unsure = put_in(flagged, ["mcp_servers", Access.at(0), "override"], "yes")
    assert {:error, [message]} = Bundle.validate(unsure)
    assert message =~ "override is true or false"
  end

  test "a document whose hash is not the announced hash never reaches disk", context do
    tampered = put_in(@document, ["agents"], [])
    bundles = start(context, fetch: fn _ -> {:ok, fetched(tampered, context.hash, 3)} end)

    assert {:error, {:hash_mismatch, expected, actual}} =
             Bundles.announce(bundles, announcement(context))

    assert expected == context.hash
    assert actual == Bundle.hash(tampered)

    assert Bundles.current(bundles) == nil
    assert Bundles.current_hash() == nil
    assert materialised(context) == []
  end

  test "a document that does not validate is refused", context do
    broken = Map.put(@document, "skills", [%{"name" => "no-manifest", "files" => %{}}])
    hash = Bundle.hash(broken)
    bundles = start(context, fetch: fn _ -> {:ok, fetched(broken, hash, 4)} end)
    announced = %{"channel" => "stable", "version" => 4, "bundle_hash" => hash}

    assert {:error, {:invalid_bundle, [message]}} = Bundles.announce(bundles, announced)
    assert message =~ "SKILL.md"
    assert Bundles.current(bundles) == nil
  end

  test "when the fetch fails, inline servers are applied and nothing becomes current", context do
    bundles = start(context, fetch: fn _ -> {:error, :disconnected} end)

    params = Map.put(announcement(context), "mcp_servers", @document["mcp_servers"])
    assert {:fallback, applied} = Bundles.announce(bundles, params)
    assert applied.reason == {:fetch_failed, :disconnected}
    assert Bundles.current(bundles) == nil

    # And without the inline copy there is nothing to fall back to.
    assert {:error, {:fetch_failed, :disconnected}} =
             Bundles.announce(bundles, announcement(context))
  end

  test "a version this pod never saw is fetched for a session, not made current", context do
    # An earlier version with no skill and an agent that does not list one; a version
    # whose agent named a skill it lacked would rightly be refused.
    older =
      @document
      |> Map.put("skills", [])
      |> Map.put("agents", [%{"name" => "reviewer", "definition" => "You review."}])

    older_hash = Bundle.hash(older)

    bundles =
      start(context,
        fetch: fn
          %{"hash" => ^older_hash} -> {:ok, fetched(older, older_hash, 2)}
          _ -> {:ok, fetched(@document, context.hash, 3)}
        end
      )

    assert {:ok, _} = Bundles.announce(bundles, announcement(context))
    pin = %{version: 2, hash: older_hash, channel: "stable"}
    assert {:ok, dir} = Bundles.ensure(bundles, pin)
    assert File.dir?(Path.join(dir, "agents"))
    assert {:ok, ^dir} = Bundles.dir_for(bundles, 2)

    assert Bundles.current(bundles).hash == context.hash
  end

  # The pod was not running when v3 was published, so it restarted with v2 current and
  # handed v2's servers to its registry. The first session pinned to v3 lands before the
  # plane's announcement is applied.
  test "a session pinned to a version newer than the current one makes it current", context do
    older = older_version()
    older_hash = Bundle.hash(older)
    mcp = fake_mcp()

    bundles =
      start(context,
        mcp: mcp,
        fetch: fn
          %{"hash" => ^older_hash} -> {:ok, fetched(older, older_hash, 2)}
          _ -> {:ok, fetched(@document, context.hash, 3)}
        end
      )

    announced = %{"channel" => "stable", "version" => 2, "bundle_hash" => older_hash}
    assert {:ok, _} = Bundles.announce(bundles, announced)
    assert_receive {:servers, ^mcp, [%{"name" => "jira", "tools" => ["get_issue"]}]}

    pin = %{version: 3, hash: context.hash, channel: "stable"}
    assert {:ok, dir} = Bundles.ensure(bundles, pin)
    assert File.dir?(Path.join(dir, "skills"))

    hash = context.hash
    assert %{hash: ^hash, version: 3} = Bundles.current(bundles)
    assert Bundles.current_hash() == hash
    assert_receive {:servers, ^mcp, [%{"name" => "jira", "tools" => ["get_issue", "comment"]}]}

    # The index says so too, so a restart comes back on v3.
    assert Jason.decode!(File.read!(Path.join(context.state_dir, "bundles/index.json")))["current"] ==
             hash
  end

  test "two pods offer a session on one version the same tools, whichever it lands on", context do
    older = older_version()
    older_hash = Bundle.hash(older)

    fetch = fn
      %{"hash" => ^older_hash} -> {:ok, fetched(older, older_hash, 2)}
      _ -> {:ok, fetched(@document, context.hash, 3)}
    end

    # Pod 0 heard the v3 publish; pod 1 was down for it and restarted on v2, on its own volume.
    {mcp_0, mcp_1} = {fake_mcp(), fake_mcp()}
    pod_0 = start(context, mcp: mcp_0, fetch: fetch)
    assert {:ok, _} = Bundles.announce(pod_0, announcement(context))

    pod_1_dir = Path.join(context.state_dir, "pod-1")
    pod_1 = start(%{context | state_dir: pod_1_dir}, mcp: mcp_1, fetch: fetch)
    older_announcement = %{"channel" => "stable", "version" => 2, "bundle_hash" => older_hash}
    assert {:ok, _} = Bundles.announce(pod_1, older_announcement)

    assert_receive {:servers, ^mcp_0, offered_on_0}
    assert_receive {:servers, ^mcp_1, offered_on_1}
    refute offered_on_0 == offered_on_1

    pin = %{version: 3, hash: context.hash, channel: "stable"}
    assert {:ok, _} = Bundles.ensure(pod_0, pin)
    assert {:ok, _} = Bundles.ensure(pod_1, pin)

    assert_receive {:servers, ^mcp_1, now_on_1}
    assert now_on_1 == offered_on_0
    assert Bundles.current(pod_1).hash == context.hash
  end

  test "the index survives a restart", context do
    fetch = fn _ -> {:ok, fetched(@document, context.hash, 3)} end
    {id, bundles} = start_named(context, fetch: fetch)
    assert {:ok, _} = Bundles.announce(bundles, announcement(context))
    :ok = stop_supervised(id)
    assert Bundles.current_hash() == nil

    {_id, again} = start_named(context, fetch: fn _ -> {:error, :nothing_should_be_fetched} end)
    assert %{version: 3} = Bundles.current(again)
    assert Bundles.current_hash() == context.hash
    assert {:ok, _} = Bundles.dir_for(again, 3)
  end

  test "current/0 is nil when no registry is running" do
    assert Bundles.current() == nil
    assert Bundles.current_hash() == nil
  end

  defp start(context, opts) do
    {_id, pid} = start_named(context, opts)
    pid
  end

  defp start_named(context, opts) do
    id = {Bundles, System.unique_integer([:positive])}

    pid =
      start_supervised!(
        Supervisor.child_spec(
          {Bundles, Keyword.merge([name: nil, state_dir: context.state_dir, mcp: nil], opts)},
          id: id,
          restart: :temporary
        )
      )

    {id, pid}
  end

  defp announcement(context) do
    %{"channel" => "stable", "version" => 3, "bundle_hash" => context.hash}
  end

  # The version before `@document`: no skill, an agent that names none, and the server
  # with one tool fewer. A version whose agent named a skill it lacked would be refused.
  defp older_version do
    @document
    |> Map.put("skills", [])
    |> Map.put("agents", [%{"name" => "reviewer", "definition" => "You review."}])
    |> put_in(["mcp_servers", Access.at(0), "tools"], ["get_issue"])
  end

  # Stands in for the MCP registry: it takes the servers it is handed, tells the test which
  # and answers their tool names, as the registry answers after discovery.
  defp fake_mcp do
    start_supervised!(
      Supervisor.child_spec(
        {__MODULE__.FakeMCP, self()},
        id: {:fake_mcp, System.unique_integer([:positive])}
      )
    )
  end

  defmodule FakeMCP do
    use GenServer

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    @impl GenServer
    def init(test), do: {:ok, test}

    @impl GenServer
    def handle_call({:put_servers, configs}, _from, test) do
      send(test, {:servers, self(), configs})
      {:reply, {:ok, Enum.flat_map(configs, &List.wrap(&1["tools"]))}, test}
    end
  end

  # What the plane answers `bundle.fetch` with.
  defp fetched(content, hash, version) do
    %{"content" => content, "hash" => hash, "channel" => "stable", "version" => version}
  end

  defp materialised(context) do
    context.state_dir |> Path.join("bundles/*") |> Path.wildcard() |> Enum.filter(&File.dir?/1)
  end
end
