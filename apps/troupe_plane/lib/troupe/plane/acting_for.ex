defmodule Troupe.Plane.ActingFor do
  @moduledoc """
  The assertion that tells an MCP server who a system's call is for.

  A profile calls a server as itself, with its own client-credentials token, and a server
  told no more cannot tell whose turn the call is in. On a server the profile marks
  `actingFor`, each call in a turn with a person or a team behind it carries
  `X-Acting-For-Assertion`, a JWT the plane signs here for that server and that turn: the
  server narrows what the system is shown to what the person may see, and records them. It
  narrows and never widens; a call without it is the system's own view.

  ## Who is named

  Read off the plane's rows, never taken from the pod: the pod names the session it holds
  and the person whose input started the turn, and the plane checks both.

    * **The turn's person**, where the pod names one who may steer the session (its owner,
      or somebody it is shared with to control).
    * Otherwise by what started the session. A **person's session**: its owner. An **own
      trigger**'s run: the trigger's owner, the person its principal is theirs for. A **team
      trigger**'s run: the team, as the identity provider's groups the team draws its
      members from, with no `sub` or `email`. A **repository trigger**'s run: nobody, and
      no header.
    * Nobody, and no header, where none of those is a person or a team the plane knows: a
      session a service principal started, a team with no linked group.

  A person is named by their subject at the identity provider (`sub`), their `email`, their
  `preferred_username` (the user name the directory holds) and their `groups` (the
  identity provider's groups they are in), each where the directory has it. A person the
  identity provider has deactivated is refused, and the call with them.

  ## The assertion

  ES256, signed through the plane's transit key as its session tokens are (`Tokens.mint/2`),
  `kid` the key version's thumbprint, published with every version at
  `/.well-known/jwks.json`. `iss` the plane's base URL, `aud` the server's URL as the
  profile names it, `act` the subject the profile's identity at that server signs its
  client assertion as (the one its bearer token names), `src` the session or the trigger,
  ten minutes' life. Audited as `mcp.acting_for` under the server, with whom it names and
  never the assertion.
  """

  import Ecto.Query

  alias Troupe.Plane.{Audit, Identity, Principals, Proposals, Repo, Sessions, Tokens}
  alias Troupe.Plane.Fleet.Extends
  alias Troupe.Plane.GitHub.Issue
  alias Troupe.Plane.Identity.{ServicePrincipal, Team, User}
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Triggers.{Run, Trigger}
  alias Troupe.Protocol.Error
  alias Troupe.WorkerProfile.MCPIdentity

  # The most a server takes (`exp - iat`), and what the pod reuses one for, less a minute.
  @lifetime 600
  @control ~w(admin control)a

  @typedoc "Who an assertion names: a person, a team by its groups, or nobody."
  @type named ::
          {:person, User.t(), map()} | {:team, Team.t(), [String.t()], map()} | :none

  @doc """
  An assertion for a call to the profile's `server` in `session`'s turn for `actor` (the
  subject of the person whose input started it, or `nil`): `%{"assertion", "expires_at",
  "names"}`, or `%{"none" => reason}` where nobody is named and the call goes without one.

  `by` is who asked, for the audit trail: the pod. `opts` reach `Tokens.mint/2`.
  """
  @spec issue(Session.t(), String.t(), String.t() | nil, String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def issue(%Session{} = session, server, actor, by, opts \\ []) do
    with {:ok, url, act} <- told(session.profile, server),
         {:ok, named} <- named(session, actor) do
      case named do
        :none ->
          {:ok, %{"none" => "nobody is named for this turn: the call goes without an assertion"}}

        named ->
          mint(session, server, url, act, named, by, opts)
      end
    end
  end

  # The server as the profile's pods load it, and the subject its identity there signs as:
  # a server the profile does not mark, or calls otherwise than as itself, is told nobody.
  defp told(profile, server) do
    with {:ok, spec} <- spec_of(profile),
         {:ok, entry} <- entry(spec, profile, server) do
      identity =
        spec
        |> Map.get("mcpIdentities")
        |> List.wrap()
        |> Enum.find(&(is_map(&1) and &1["server"] == server))

      case identity && MCPIdentity.subject(MCPIdentity.from_spec(identity)) do
        act when is_binary(act) and act != "" ->
          {:ok, entry["url"], act}

        _none ->
          {:error,
           Error.new(:unavailable, %{
             server: server,
             reason: "#{profile} gives #{server} no identity in mcpIdentities to name as act"
           })}
      end
    end
  end

  defp spec_of(profile) do
    case Extends.resolve(profile) do
      {:ok, resolved} -> {:ok, resolved.attrs["spec"] || %{}}
      {:error, reason} -> {:error, Error.new(:unavailable, %{profile: profile, reason: reason})}
    end
  end

  defp entry(spec, profile, server) do
    case Enum.find(List.wrap(spec["mcpServers"]), &(is_map(&1) and &1["name"] == server)) do
      %{"actingFor" => true, "credentialMode" => "client_credentials", "url" => url} = entry
      when is_binary(url) ->
        {:ok, entry}

      nil ->
        {:error,
         Error.new(:not_found, %{server: server, reason: "#{profile}'s pods load no #{server}"})}

      _other ->
        {:error,
         Error.new(:forbidden, %{
           server: server,
           reason:
             "#{profile} does not tell #{server} who a turn is for: actingFor is set on a " <>
               "server it calls as itself"
         })}
    end
  end

  # -- who --------------------------------------------------------------------

  @doc """
  Who an assertion for a call in `session`'s turn for `actor` names, as the moduledoc
  says, or why it may not be made.
  """
  @spec named(Session.t(), String.t() | nil) :: {:ok, named()} | {:error, Error.t()}
  def named(%Session{} = session, actor) do
    trigger = trigger_of(session)
    src = source(trigger)

    case turn_person(session, actor) do
      %User{} = user -> person(user, src)
      nil -> by_origin(session, trigger, src)
    end
  end

  # The person the pod says the turn is for, where they may steer the session: a subject
  # the plane has no person for, a principal, or a viewer is not taken from a pod.
  defp turn_person(_session, nil), do: nil
  defp turn_person(_session, "svc:" <> _principal), do: nil

  defp turn_person(session, actor) when is_binary(actor) do
    case Identity.get_user(actor) do
      %User{kind: "user"} = user -> if Sessions.role_for(user, session) in @control, do: user
      _other -> nil
    end
  end

  defp turn_person(_session, _actor), do: nil

  defp by_origin(_session, %Trigger{} = trigger, src) do
    cond do
      Issue.repository?(trigger.source) ->
        {:ok, :none}

      owner = own_owner(trigger) ->
        case Identity.get_user(owner) do
          %User{kind: "user"} = user -> person(user, src)
          _gone -> {:ok, :none}
        end

      true ->
        team(trigger, src)
    end
  end

  defp by_origin(%Session{owner_subject: owner}, nil, src) do
    case owner && Identity.get_user(owner) do
      %User{kind: "user"} = user -> person(user, src)
      _nobody -> {:ok, :none}
    end
  end

  defp person(%User{active: false}, _src),
    do: {:error, Error.new(:forbidden, %{reason: "the person behind this turn is deactivated"})}

  defp person(%User{} = user, src), do: {:ok, {:person, user, src}}

  defp team(%Trigger{team_id: team_id}, src) do
    with %Team{} = team <- Identity.fetch_team(team_id),
         [_ | _] = groups <- team |> Identity.links_of() |> Enum.map(& &1.group.external_id) do
      {:ok, {:team, team, Enum.uniq(groups), src}}
    else
      _none -> {:ok, :none}
    end
  end

  # The person an own trigger is theirs for: its principal is the one a yes makes for its
  # sponsor in the trigger's team.
  defp own_owner(%Trigger{principal_id: id, team_id: team_id}) do
    with %ServicePrincipal{sponsor_subject: sponsor, subject: subject}
         when is_binary(sponsor) <- Principals.fetch(id),
         %Team{name: team} <- Identity.fetch_team(team_id),
         true <- subject == Proposals.own_subject(team, sponsor) do
      sponsor
    else
      _not_own -> nil
    end
  end

  # The trigger whose run made the session, for a session a trigger started.
  defp trigger_of(%Session{origin: %{"kind" => "trigger"}, id: id}) do
    Repo.one(
      from(r in Run,
        join: t in assoc(r, :trigger),
        where: r.session_id == ^id,
        order_by: [desc: r.fired_at],
        limit: 1,
        select: t
      )
    )
  end

  defp trigger_of(_session), do: nil

  defp source(%Trigger{name: name}), do: %{"kind" => "trigger", "name" => name}
  defp source(nil), do: %{"kind" => "session"}

  # -- the assertion ----------------------------------------------------------

  # A server checks `iss` against the issuers it was configured with: an assertion with
  # none is refused there, so none is signed.
  defp mint(session, server, url, act, named, by, opts) do
    case Keyword.get(opts, :issuer, Application.get_env(:troupe_plane, :issuer)) do
      issuer when is_binary(issuer) and issuer != "" ->
        signed(session, server, url, act, named, by, Keyword.put(opts, :issuer, issuer))

      _none ->
        {:error, Error.new(:unavailable, %{reason: "the plane has no issuer to name"})}
    end
  end

  defp signed(session, server, url, act, named, by, opts) do
    claims = Map.merge(%{"act" => act}, claims_of(named))

    case Tokens.mint(claims, Keyword.merge([audience: url, lifetime: @lifetime], opts)) do
      {:ok, assertion, minted} ->
        names = Map.take(minted, ~w(sub email preferred_username groups src act))

        {:ok, _} =
          Audit.record(
            by,
            "mcp.acting_for",
            server,
            %{
              "session_id" => session.id,
              "profile" => session.profile,
              "names" => names,
              "expires_at" => minted["exp"]
            },
            on_behalf_of: on_behalf_of(named)
          )

        {:ok, %{"assertion" => assertion, "expires_at" => minted["exp"], "names" => names}}

      {:error, reason} ->
        {:error, Error.new(:unavailable, %{reason: "no assertion signed: #{inspect(reason)}"})}
    end
  end

  defp claims_of({:person, %User{} = user, src}) do
    %{
      "sub" => user.subject,
      "email" => user.email,
      "preferred_username" => user.user_name,
      "groups" => Identity.group_ids_for(user),
      "src" => src
    }
    |> Map.reject(fn {_claim, value} -> value in [nil, "", []] end)
  end

  defp claims_of({:team, _team, groups, src}), do: %{"groups" => groups, "src" => src}

  defp on_behalf_of({:person, %User{subject: subject}, _src}), do: subject
  defp on_behalf_of({:team, %Team{name: name}, _groups, _src}), do: "team:#{name}"
end
