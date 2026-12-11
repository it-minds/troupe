defmodule Troupe.Plane.DataCase do
  @moduledoc """
  A test with a database.

  Each test runs in a transaction that is rolled back, so they are independent and can
  run concurrently. Skipped loudly when there is no database, because a test suite that
  quietly stops covering the plane is worse than one that fails.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox
  alias Troupe.Plane.Repo
  alias Troupe.Plane.Settings

  using do
    quote do
      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Troupe.Eventually
      import Troupe.Plane.DataCase

      alias Troupe.Plane.Repo
    end
  end

  setup tags do
    pid = Sandbox.start_owner!(Repo, shared: not tags[:async])
    on_exit(fn -> Sandbox.stop_owner(pid) end)

    # Platform settings are remembered for five seconds, which is right in production and
    # wrong across a rollback: a setting written by one test and rolled back would still be
    # cached when the next one read it, and the failure would land in whichever test ran
    # within five seconds rather than in the one that caused it.
    Settings.invalidate()
    on_exit(&Settings.invalidate/0)

    :ok
  end

  @doc "A user in the given groups, as SCIM or a login would have left them."
  @spec person(String.t(), [String.t()]) :: Troupe.Plane.Identity.User.t()
  def person(subject, group_ids \\ []) do
    alias Troupe.Plane.Identity

    {:ok, user} =
      Identity.upsert_user(%{
        subject: subject,
        email: "#{subject}@example.test",
        display_name: subject
      })

    for id <- group_ids do
      {:ok, _} = Identity.upsert_group(%{external_id: id, display_name: id})
    end

    {:ok, _} = Identity.set_memberships(user, group_ids)
    user
  end

  @doc """
  A service principal, with a sponsor invented for it.

  Most tests that need a principal do not care who sponsors it — they care that it exists
  and can act. But a principal without a sponsor cannot exist, on purpose, so this makes
  one: a person in the team's own group, which is what `Principals.create/3` requires.
  A test that cares about the sponsor passes `:sponsor` and this leaves it alone.
  """
  @spec principal!(Troupe.Plane.Identity.Team.t(), map() | keyword(), String.t()) ::
          {:ok, Troupe.Plane.Identity.ServicePrincipal.t(), String.t()} | {:error, term()}
  def principal!(team, attrs, by \\ "root") do
    alias Troupe.Plane.{Identity, Principals, Repo}

    attrs = Map.new(attrs)
    group = Repo.get(Identity.Group, team.group_id)

    sponsor =
      Map.get(attrs, :sponsor) ||
        person("sponsor-#{team.name}@example.test", [group.external_id]).subject

    Principals.create(team, Map.put(attrs, :sponsor, sponsor), by)
  end

  @doc """
  An enabled team over a group, with a grant on a profile. `github:` is the team's GitHub
  policy, its repositories among it.
  """
  @spec team_with_grant(String.t(), String.t(), keyword()) :: Troupe.Plane.Identity.Team.t()
  def team_with_grant(group_id, profile, opts \\ []) do
    alias Troupe.Plane.Identity

    {:ok, group} = Identity.upsert_group(%{external_id: group_id, display_name: group_id})
    {:ok, team} =
      Identity.enable_team(
        group,
        Map.new(
          Keyword.take(opts, [:name, :budget_micros, :volume_storage_class, :volume_size, :github])
        )
      )
    {:ok, _} = Identity.grant(team, profile, Map.new(Keyword.take(opts, [:volume_mode])))
    team
  end

  @doc """
  A session running on a pod, as the plane leaves it once the pod has answered: placed
  there (`pending` on that pod) and then admitted (`active`).
  """
  @spec started_on(String.t(), Troupe.Plane.Fleet.Worker.t()) ::
          {:ok, Troupe.Plane.Sessions.Session.t()} | {:error, term()}
  def started_on(session_id, worker) do
    alias Troupe.Plane.Sessions

    with {:ok, _placed} <- Sessions.place(session_id, worker),
         do: Sessions.admitted(session_id)
  end

  @doc """
  The last tenth of a second of the minute before this one: less than a minute ago once
  the clock is short of :58, and it waits for the next minute where it is not. A run moved
  there is one that a firing a moment from now meets across the minute's turn.
  """
  @spec before_minute_turn!() :: DateTime.t()
  def before_minute_turn! do
    second = DateTime.utc_now().second
    if second >= 58, do: Process.sleep((60 - second) * 1_000)

    DateTime.utc_now()
    |> Map.merge(%{second: 0, microsecond: {0, 6}})
    |> DateTime.add(-100, :millisecond)
  end

  @doc """
  A trigger's run, as `Triggers.run_json/2` answers it, moved back to `at` under the key
  `prefix` and `at`'s minute: as the release before keyed a firing by hand.
  """
  @spec backdate_run!(map(), String.t(), DateTime.t()) :: struct()
  def backdate_run!(%{"id" => id}, prefix, at) do
    minute = at |> DateTime.truncate(:second) |> Map.put(:second, 0)

    Troupe.Plane.Triggers.Run
    |> Repo.get!(id)
    |> Ecto.Changeset.change(fired_at: at, idempotency_key: prefix <> DateTime.to_iso8601(minute))
    |> Repo.update!()
  end

  @doc """
  Point the plane's object store at a bucket made for this test, and answer its store. At
  the test's end the bucket's objects and the bucket go, and the configuration is put back.
  For keys a test cannot make its own (a signed release names its version): the
  development store is one bucket for every checkout on the machine, so such keys, and
  the deletes of them, would be another run's as well.
  """
  @spec own_object_bucket_on_exit() :: Troupe.ObjectStore.t()
  def own_object_bucket_on_exit do
    previous = Application.get_env(:troupe_protocol, :object_store, [])
    bucket = "troupe-test-#{System.unique_integer([:positive])}-#{:rand.uniform(1_000_000)}"
    Application.put_env(:troupe_protocol, :object_store, Keyword.put(previous, :bucket, bucket))

    store = Troupe.ObjectStore.from_env()
    :ok = Troupe.ObjectStore.create_bucket(store)

    ExUnit.Callbacks.on_exit(fn ->
      Troupe.ObjectStore.delete_prefix(store, "")
      Troupe.ObjectStore.delete_bucket(store)
      Application.put_env(:troupe_protocol, :object_store, previous)
    end)

    store
  end

  @doc """
  At the test's end, delete the objects of the artifacts and upload handles the test made,
  and nothing else (`track_artifact_objects/0`, `delete_artifact_objects/1`).
  """
  @spec delete_artifact_objects_on_exit() :: :ok
  def delete_artifact_objects_on_exit do
    tracker = track_artifact_objects()
    ExUnit.Callbacks.on_exit(fn -> delete_artifact_objects(tracker) end)
  end

  @doc """
  Note every artifact id and upload handle the plane's queries carry from now on, from any
  process. The development object store is one bucket for every checkout on the machine,
  where the database is one per checkout: a test that emptied the whole `artifacts/` prefix
  took the objects of another checkout's suite running beside it, whose artifacts then
  answered 404. The ids are noted as the queries run rather than read back at the end,
  since by then a supervised process stopped mid-query may have taken the sandbox's
  connection, and the rows, with it.
  """
  @spec track_artifact_objects() :: {term(), pid()}
  def track_artifact_objects do
    {:ok, seen} = Agent.start(fn -> MapSet.new() end)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:troupe, :plane, :repo, :query],
        &__MODULE__.note_artifact_objects/4,
        seen
      )

    {handler, seen}
  end

  @doc false
  def note_artifact_objects(_event, _measurements, %{params: params}, seen) do
    case Enum.flat_map(params, &object_prefix/1) do
      [] -> :ok
      prefixes -> Agent.update(seen, &Enum.into(prefixes, &1))
    end
  end

  def note_artifact_objects(_event, _measurements, _metadata, _seen), do: :ok

  defp object_prefix(<<"art-", id::binary-size(16)>> = artifact),
    do: if(base32?(id), do: ["artifacts/#{artifact}/"], else: [])

  defp object_prefix(<<"up-", id::binary-size(24)>> = handle),
    do: if(base32?(id), do: ["artifact-uploads/#{handle}/"], else: [])

  defp object_prefix(_param), do: []

  defp base32?(id),
    do: for(<<c <- id>>, reduce: true, do: (ok -> ok and (c in ?a..?z or c in ?2..?7)))

  @doc "Stop noting, and delete the objects under every artifact and upload handle noted."
  @spec delete_artifact_objects({term(), pid()}) :: :ok
  def delete_artifact_objects({handler, seen}) do
    :telemetry.detach(handler)
    store = Troupe.ObjectStore.from_env()
    for prefix <- Agent.get(seen, & &1), do: _ = Troupe.ObjectStore.delete_prefix(store, prefix)
    Agent.stop(seen)
  end
end
