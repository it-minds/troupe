# The level is the VM's, which the next app's suite in the same `mix test` shares, so it
# is put back as this one ends.
level = Logger.level()
Logger.configure(level: :warning)
ExUnit.after_suite(fn _result -> Logger.configure(level: level) end)

# One test in this app — the end-to-end control channel — needs a real plane on the
# other end of the socket, and a plane needs a database. Started here rather than in a
# case template because nothing else here wants one, and absent quietly because the rest
# of the suite does not depend on it. The database is this checkout's own, made and
# migrated as the plane's suite makes it, and that answer decides whether the repo is
# there at all: the tests that want it ask `Process.whereis/1` and say what is missing,
# which the repo's own start cannot say — it answers `{:ok, pid}` with no database, which
# left every one of those messages unreachable and the tests waiting on a connection.
Code.require_file("../../troupe_plane/test/support/test_database.exs", __DIR__)

case Troupe.Plane.TestDatabase.ensure() do
  :ok ->
    {:ok, _pid} = Troupe.Plane.Repo.start_link(pool: Ecto.Adapters.SQL.Sandbox)
    Ecto.Adapters.SQL.Sandbox.mode(Troupe.Plane.Repo, :manual)

  {:error, _reason} ->
    :ok
end

# Taking a real plane down, for the handful of tests that bring one up. A script, so
# it stays out of this app's beams and out of the boundary check; see its moduledoc.
Code.require_file("support/plane_helper.exs", __DIR__)

ExUnit.start(capture_log: true)
