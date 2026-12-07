defmodule Troupe.Plane.Release do
  @moduledoc """
  What a release can be told to do before it starts serving.

  A release has no Mix, so `mix ecto.migrate` is not available in a container. This is
  the same work reached the way a release reaches anything: `bin/troupe_plane eval
  'Troupe.Plane.Release.migrate()'`, which is what the deployment runs before the plane
  comes up.

  Deliberately not run from the application's `start/2`. Two replicas starting at once
  would both migrate, and a migration that failed would look like a plane that would not
  boot rather than like a migration that failed.

  And `Troupe.Plane.Release.openbao_setup()`, the chart's OpenBao setup Job, which writes
  what the release needs in OpenBao with a token the operator made for that alone.
  """

  import Ecto.Query, only: [from: 2]

  alias Troupe.KMS.Setup
  alias Troupe.Plane.Identity.Grant
  alias Troupe.Plane.{KMSCheck, Repo, Tokens}

  @app :troupe_plane

  @doc "Bring the database up to date."
  @spec migrate() :: :ok
  def migrate do
    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end

    :ok
  end

  @doc "Roll one repo back to a version. For an operator with a problem, not for a deploy."
  @spec rollback(module(), non_neg_integer()) :: :ok
  def rollback(repo, version) do
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
    :ok
  end

  @doc """
  Write what this release needs in OpenBao: the chart's `troupe-plane-openbao-setup` Job,
  `bin/troupe_plane eval 'Troupe.Plane.Release.openbao_setup()'`, with the operator's token
  in `TROUPE_BAO_SETUP_TOKEN` (`Troupe.KMS.Setup` says what it writes and what it never
  touches). Raises, so the Job fails, when any step failed or there is no token; every step
  is said on its own line first.

  The plane's own credential is never used: the plane may not write policies, and this is
  the operator's token for this one run.
  """
  @spec openbao_setup() :: :ok
  def openbao_setup do
    Application.load(@app)
    {:ok, _apps} = Application.ensure_all_started(:req)

    case openbao_setup(System.get_env()) do
      {:ok, _results} ->
        :ok

      {:error, results} when is_list(results) ->
        failed = for {step, :failed, _why} <- results, do: step
        raise "the OpenBao setup failed at #{Enum.join(failed, ", ")}; every other step is done"

      {:error, sentence} ->
        raise sentence
    end
  end

  @doc """
  `openbao_setup/0` with its environment given: `TROUPE_BAO_SETUP_TOKEN`, `TROUPE_BAO_ADDR`,
  `TROUPE_BAO_AUTH_PATH`, `TROUPE_BAO_ROLE`, `TROUPE_PLANE_NAMESPACE`,
  `TROUPE_NAMESPACE_PREFIX`, `TROUPE_BAO_PEOPLE` and the plane's `TROUPE_BASE_URL`, as the
  chart sets them. `opts` go to `Troupe.KMS.Setup.run/2` (`:say`).
  """
  @spec openbao_setup(%{optional(String.t()) => String.t()}, keyword()) ::
          {:ok, [Setup.result()]} | {:error, [Setup.result()] | String.t()}
  def openbao_setup(env, opts \\ []) do
    case presence(env["TROUPE_BAO_SETUP_TOKEN"]) do
      nil ->
        {:error,
         "TROUPE_BAO_SETUP_TOKEN is not set: the setup Job writes with the token in the Secret bao.setup.tokenSecret names, and without one it writes nothing."}

      token ->
        say = Keyword.get(opts, :say, &IO.puts/1)

        {profiles, unread} =
          case profiles() do
            {:ok, profiles} ->
              {profiles, []}

            {:error, why} ->
              say.("openbao setup: profiles: failed (#{why})")
              {[], [{"profiles", :failed, why}]}
          end

        address = presence(env["TROUPE_BAO_ADDR"]) || transit()[:address]
        run = Keyword.merge([address: address, token: token, say: say], opts)

        case Setup.run(openbao_plan(env, profiles), run) do
          {:ok, results} when unread == [] -> {:ok, results}
          {_ok_or_error, results} when is_list(results) -> {:error, unread ++ results}
          refused -> refused
        end
    end
  end

  @doc """
  What `openbao_setup/1` writes for this environment and these profiles, `{profile, teams}`
  each: the plane's names as `Troupe.Plane.KMSCheck` reads them, the chart's role and
  namespaces, and people's keys where `TROUPE_BAO_PEOPLE` is `"true"`, trusting assertions
  from this plane's own address.
  """
  @spec openbao_plan(%{optional(String.t()) => String.t()}, [{String.t(), [String.t()]}]) ::
          Setup.plan()
  def openbao_plan(env, profiles) do
    people =
      if env["TROUPE_BAO_PEOPLE"] == "true" do
        [
          issuer: presence(env["TROUPE_BASE_URL"]) || "https://#{env["TROUPE_HOST"] || "localhost"}",
          auth_path: Application.get_env(@app, :person_auth_path, "jwt")
        ]
      end

    KMSCheck.names()
    |> Keyword.merge(
      auth_path: presence(env["TROUPE_BAO_AUTH_PATH"]) || "kubernetes",
      plane_role: presence(env["TROUPE_BAO_ROLE"]) || "troupe-plane",
      namespace: presence(env["TROUPE_PLANE_NAMESPACE"]) || "troupe-system",
      audience: Tokens.kms_audience(),
      namespace_prefix: presence(env["TROUPE_NAMESPACE_PREFIX"]) || "troupe-w-",
      profiles: profiles,
      people: people
    )
    |> Setup.plan()
  end

  # Every profile some team is granted, with those teams: in GitOps mode too, since the
  # grants are the plane's own rows whichever mode holds the profiles.
  defp profiles do
    query = from(g in Grant, join: t in assoc(g, :team), select: {g.profile, t.name})

    case Ecto.Migrator.with_repo(Repo, fn _repo -> Repo.all(query) end) do
      {:ok, rows, _apps} ->
        {:ok,
         rows
         |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
         |> Enum.map(fn {profile, teams} -> {profile, teams |> Enum.uniq() |> Enum.sort()} end)
         |> Enum.sort()}

      {:error, reason} ->
        {:error, "could not read the grants: #{inspect(reason)}"}
    end
  rescue
    error -> {:error, "could not read the grants: #{Exception.message(error)}"}
  end

  defp transit, do: Application.get_env(@app, :transit, [])

  defp presence(nil), do: nil
  defp presence(value), do: if(String.trim(value) == "", do: nil, else: value)

  defp repos do
    Application.load(@app)
    Application.fetch_env!(@app, :ecto_repos)
  end
end
