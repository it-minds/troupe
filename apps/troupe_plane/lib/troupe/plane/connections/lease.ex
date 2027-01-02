defmodule Troupe.Plane.Connections.Lease do
  @moduledoc """
  One slot lent to a run, at one use.

  A run of a person's own trigger is owned by a principal, which holds no credential. The
  pod holding the run asks for a server's slot each time it calls or lists it, and the
  plane decides from its own rows, every time and in this order:

  1. the session is itself a trigger's run, not one spawned or forked from one;
  2. the trigger runs as its sponsor's own principal;
  3. that sponsor is an active person;
  4. the server is in the connections of the revision the run names;
  5. the owner's yes is for that revision's hash and names the server;
  6. the server in the profile's current bundle still has the slot and host said yes to.

  What is answered is an assertion for the role `troupe-lease`, good for one minute and one
  slot, and the pod exchanges it, reads the slot, uses the value for that one request and
  keeps neither. So a yes taken back, a connection removed or a trigger edited holds from
  the next call. Each lease is audited on the owner's behalf.
  """

  alias Troupe.KMS.Policy
  alias Troupe.Plane.{Audit, Connections, Identity, Repo, Tokens, Triggers}
  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Triggers.{Own, Run, Trigger, Yes}
  alias Troupe.Protocol.Error

  @doc """
  A lease on `server`'s slot for `session`, which the pod holds. `use` is `"call"` or
  `"list"`, and is what the audit row says; `by` is who asked, the pod.
  """
  @spec issue(Session.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, Error.t()}
  def issue(%Session{} = session, server, use, by) do
    with {:ok, run} <- own_run(session),
         %Trigger{} = trigger <- Triggers.fetch(run.trigger_id) || refused("the trigger is gone"),
         {:ok, owner} <- owner(trigger),
         {:ok, user} <- active(owner),
         {:ok, revision} <- revision_of(run),
         :ok <- listed(revision, server),
         :ok <- approved(trigger, revision, server),
         {:ok, now} <- as_said(trigger, session.profile, server) do
      lend(session, trigger, run, user, now, use, by)
    end
  end

  # The run's own session: one spawned or forked from it has no run, and a run whose row
  # names another session is not this one.
  defp own_run(%Session{run_id: nil}), do: refused("this session is not a trigger's run")

  defp own_run(%Session{run_id: run_id, id: id}) do
    case Repo.get(Run, run_id) do
      %Run{session_id: ^id} = run -> {:ok, run}
      _other -> refused("this session is not a trigger's run")
    end
  end

  defp owner(trigger) do
    case Own.owner_of(trigger) do
      nil -> refused("the trigger runs as no person's own principal")
      owner -> {:ok, owner}
    end
  end

  defp active(owner) do
    case Identity.get_user(owner) do
      %User{kind: "user", active: true} = user -> {:ok, user}
      _gone -> refused("the person the trigger is theirs for is not active")
    end
  end

  defp revision_of(%Run{revision_id: id}) do
    case Triggers.revision(id) do
      nil -> refused("the run names no revision")
      revision -> {:ok, revision}
    end
  end

  defp listed(revision, server) do
    if server in revision.connections,
      do: :ok,
      else: refused("the trigger does not name #{server}")
  end

  defp approved(
         %Trigger{connections_yes: %{"hash" => hash, "servers" => servers}},
         revision,
         server
       ) do
    if hash == revision.hash and Enum.any?(servers, &(&1["server"] == server)),
      do: :ok,
      else: refused("nobody has said yes to #{server} for this version of the trigger")
  end

  defp approved(_trigger, _revision, server),
    do: refused("nobody has said yes to #{server} for this version of the trigger")

  defp as_said(trigger, profile, server) do
    found = Enum.find(Connections.person_servers(profile), &(&1.name == server))

    if found && Yes.covers?(trigger.connections_yes, found),
      do: {:ok, found},
      else: refused("#{server} is not the server the yes was said to")
  end

  defp lend(session, trigger, run, user, server, use, by) do
    name = User.kms_name(user)

    case Tokens.mint_kms_lease_assertion(name, server.slot) do
      {:ok, assertion, claims} ->
        team = Identity.fetch_team(trigger.team_id)

        {:ok, _} =
          Audit.record(
            by,
            "connection.lease",
            server.name,
            %{
              "session_id" => session.id,
              "trigger" => "#{team.name}/#{trigger.name}",
              "run" => run.id,
              "slot" => server.slot,
              "use" => use,
              "expires_at" => claims["exp"]
            },
            on_behalf_of: user.subject
          )

        {:ok,
         %{
           "assertion" => assertion,
           "expires_at" => claims["exp"],
           "host" => server.host,
           "key_manager" => %{
             "name" => name,
             "slot" => server.slot,
             "role" => Policy.lease_policy_name()
           }
         }}

      {:error, reason} ->
        {:error, Error.new(:unavailable, %{reason: "no assertion signed: #{inspect(reason)}"})}
    end
  end

  defp refused(reason), do: {:error, Error.new(:forbidden, %{reason: reason})}
end
