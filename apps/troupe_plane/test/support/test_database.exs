defmodule Troupe.Plane.TestDatabase do
  @moduledoc """
  The plane's test database, made ready before a suite starts its repo.

  Every checkout has a database of its own (`config/config.exs` names it from the
  checkout's path): two checkouts' suites on one database lock the same rows from two
  sandboxes and deadlock. So the first run in a new checkout finds no database, and a
  branch with a new migration finds it unmigrated. This creates it where it is missing
  and runs whatever migration it lacks, then lets the repo go, so the suite starts it
  under its sandbox as before.

  A server that does not answer is `{:error, reason}`, and the suite's helper skips loudly
  on it. A server that answers but cannot have the database made ready raises, because a
  suite that skips a migration which did not run stops covering the plane without saying
  so.

  A script, not a module of the build, so the worker's suite can load it as the plane's
  does: the worker's control-channel tests run against a real plane too.
  """

  alias Ecto.Adapters.Postgres
  alias Troupe.Plane.Repo

  @spec ensure() :: :ok | {:error, term()}
  def ensure do
    config = Repo.config()

    with :ok <- reachable(config) do
      prepare(config)
    end
  end

  @doc """
  Whether a server answers at the address `config` names, asked with a socket of its own.

  The repo cannot answer it: `Repo.start_link/1` starts its pool before the pool's first
  connection attempt and returns `{:ok, pid}` whether or not anything is listening. A
  suite that asked the repo therefore ran every test and waited out each one's queue —
  twenty seconds apiece — before failing on a connection that was never coming.

  What it answers is what the operating system said, so the message names the address and
  the reason. It says a listener is there, not that the credentials are right: a server
  that answers and then refuses the suite fails it, which is what a wrong password should
  do.
  """
  @spec reachable(keyword()) :: :ok | {:error, String.t()}
  def reachable(config) do
    host = config[:hostname] || "localhost"
    address = if is_binary(host), do: String.to_charlist(host), else: host
    port = config[:port] || 5432
    timeout = config[:connect_timeout] || 5_000

    case :gen_tcp.connect(address, port, [], timeout) do
      {:ok, socket} ->
        :ok = :gen_tcp.close(socket)
        :ok

      {:error, reason} ->
        {:error,
         "tcp connect (#{host}:#{port}): #{:inet.format_error(reason)} - #{inspect(reason)}"}
    end
  end

  defp prepare(config) do
    case Postgres.storage_up(config) do
      :ok ->
        migrate()

      {:error, :already_up} ->
        migrate()

      # Two suites of one checkout starting together: the other one made it.
      {:error, message} ->
        if message =~ "already exists" do
          migrate()
        else
          raise "the plane's test database could not be made: #{message}"
        end
    end
  end

  # On a plain pool of its own: the configured one is the suite's sandbox, which rolls
  # back whatever is written through it.
  defp migrate do
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, pid} = Repo.start_link(pool: DBConnection.ConnectionPool, pool_size: 2)

    try do
      Ecto.Migrator.run(Repo, :up, all: true, log: false)
      :ok
    after
      Supervisor.stop(pid)
    end
  end
end
