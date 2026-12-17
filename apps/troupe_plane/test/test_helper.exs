alias Ecto.Adapters.SQL.Sandbox
alias Troupe.Plane.Repo

default_kubeconfig = fn ->
  case System.fetch_env("HOME") || System.fetch_env("USERPROFILE") do
    {:ok, home} -> Path.join(home, ".kube/config")
    :error -> nil
  end
end

# The panel's tests drive a real endpoint, so it has to be listening — on port 0, because
# a test suite that claimed a fixed port would fail on a machine already running a plane.
Application.put_env(:troupe_plane, Troupe.Plane.Web.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  server: true,
  http: [ip: {127, 0, 0, 1}, port: 0],
  secret_key_base: String.duplicate("troupe-test-secret-key-base-padding", 3),
  pubsub_server: Troupe.Plane.PubSub,
  render_errors: [formats: [html: Troupe.Plane.Web.ErrorHTML], layout: false]
)

# A notification nobody's app takes is tried three times, ten and thirty seconds apart in
# production; here without the wait, so its attempts are over before the test that caused
# them is, and a test that wants the wait says so.
Application.put_env(:troupe_plane, :notification_backoff_ms, 0)

# Enrolment is a `TokenReview`, so the `:cluster` tests need a real API server. Without
# one they are excluded rather than failed — the same bargain the database gets below,
# and for the same reason: a suite that is red on every machine without a cluster is a
# suite nobody reads. `--include cluster` overrides it.
cluster =
  with path when is_binary(path) <- System.get_env("KUBECONFIG") || default_kubeconfig.(),
       true <- File.exists?(path),
       {:ok, conn} <- K8s.Conn.from_file(path, context: System.get_env("TROUPE_KUBE_CONTEXT")),
       {:ok, _} <- K8s.Client.run(conn, K8s.Client.list("v1", "Namespace")) do
    :ok
  else
    false -> {:error, :no_kubeconfig}
    nil -> {:error, :no_kubeconfig}
    {:error, reason} -> {:error, reason}
  end

without_cluster =
  case cluster do
    :ok ->
      []

    {:error, reason} ->
      IO.puts(:stderr, """

      SKIPPED: no Kubernetes cluster (#{inspect(reason)}).
      Enrolment is a TokenReview, so the `:cluster` tests need a real API server and
      did not run. Bring one up with `scripts/kind-up`.
      """)

      [:cluster]
  end

# The plane is the one app in the umbrella that needs a database. Without one its tests
# are skipped — loudly, with the command that brings it up — rather than failing in a way
# that looks like a bug in the code. This checkout's own database is made and migrated
# first, where Postgres is up, and that answer decides the skip: the repo's pool starts
# before its first connection attempt and answers `{:ok, pid}` with no database at all,
# so a suite that asked it ran every test and waited out each one's queue before failing.
Code.require_file("support/test_database.exs", __DIR__)

case Troupe.Plane.TestDatabase.ensure() do
  :ok ->
    {:ok, _pid} = Repo.start_link(pool: Sandbox)
    Sandbox.mode(Repo, :manual)
    {:ok, _} = Phoenix.PubSub.Supervisor.start_link(name: Troupe.Plane.PubSub)
    # The open watches by person, which the application starts beside the PubSub.
    {:ok, _} = :pg.start_link(Troupe.Plane.Notifications.App)
    {:ok, _} = Troupe.Plane.Web.Endpoint.start_link()
    ExUnit.start(capture_log: true, exclude: without_cluster)

  {:error, reason} ->
    IO.puts(:stderr, """

    SKIPPED: no database for the plane (#{inspect(reason)}).
    Bring one up with `scripts/dev-up`, then `MIX_ENV=test mix ecto.migrate`.
    """)

    ExUnit.start(capture_log: true, exclude: [:test])
end
