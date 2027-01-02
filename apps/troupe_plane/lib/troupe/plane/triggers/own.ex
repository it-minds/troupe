defmodule Troupe.Plane.Triggers.Own do
  @moduledoc """
  A person's own triggers (#1235, #1281): the ones that run as their own sponsored principal
  in a team, `svc:<team>/own-<handle>`, which a yes to a proposal makes and which the person
  may put themselves, a prompt of theirs on a schedule. They spend the person's budget, so
  the person may see them, switch them off and on, and remove them, as a team administrator
  may, without asking one.

  A put makes a trigger under the rules a proposal's yes makes one by: the person's own
  principal in the team, made or reused; `review: required`, the person told, one run at a
  time, the team's visibility, `approvals: deny` with `allow` holding only tools the profile
  does not ask before or deny; a run's budget no larger than a yes may give, nor than the
  person's own; the five a person may hold in a team, reruns and puts alike; refused where
  the team does not let members schedule, and on a gitops plane whose repository holds the
  triggers, where the refusal carries the `Trigger` resource to commit (a gitops plane
  whose deployment left the triggers to the plane makes it as a direct plane does). A put of a name they hold edits it, revised and audited
  as an administrator's put is. A rerun a yes made is not edited by a put: its prompt is the
  session's draft.

  Own means the trigger's principal is the subject a yes makes for this person in that
  team and the principal's sponsor is this person. A trigger under any other principal of
  the team, an administrator's made by hand included, is not theirs, and is refused as
  `forbidden` saying whose it is. A trigger in a team they are not in is `not_found`.

  A switch is a `trigger.put` of `enabled` alone and a removal a `trigger.delete`, audited
  under those actions with the person as actor and `via: own`, so the trail reads as an
  administrator's does. Where a repository holds the triggers a switch is refused as an administrator's is, the
  refusal audited; a removal is too, except of a row the cluster has no resource for, which
  nothing in the repository holds. A removal frees one of the five a person may hold in a
  team, which counts every trigger under their own principal there, on or off.

  A run now (#1490) is one ordinary run of the trigger, started by the person's hand as an
  administrator's run from the console is, audited `trigger.own.run`; one that is off, or
  that has a run still going, starts nothing and says why. Running a trigger changes
  nothing it is, so a repository that holds the triggers does not refuse it.

  A put may name `connections`, the servers acting as the person that its runs may use.
  Naming them is the person's yes (`Troupe.Plane.Triggers.Yes`): it is kept with the
  document it was said to and each server's slot and host, audited
  `trigger.connections.approve`, and taken back by a shorter or empty list
  (`trigger.connections.withdraw`). A put without the parameter keeps the names, and
  carries a yes that was in force over to the new document; one that was not is carried by
  nothing else, so a put by an app from before cannot approve by accident. A name is
  refused where the profile has no such server, where the server does not act as the
  person, and where the person has not connected it. Where a repository holds the triggers
  the names are the resource's `spec.connections`, and the three fields `team`, `name` and
  `connections` say yes to some or all of them without changing the trigger.
  """

  import Ecto.Query

  alias Troupe.Plane.{
    Audit,
    Connections,
    Gitops,
    Identity,
    Principals,
    ProfileView,
    Proposals,
    Repo,
    Sessions,
    Triggers
  }

  alias Troupe.Plane.Gitops.Triggers, as: GitopsTriggers
  alias Troupe.Plane.Identity.{ServicePrincipal, Team, User}
  alias Troupe.Plane.Proposals.Made
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Settings.Ladder
  alias Troupe.Plane.Triggers.{Chain, Cron, Run, Trigger, Yes}
  alias Troupe.Protocol.{Error, Lifespan}

  @max_prompt_bytes 65_536
  @default_budget_micros 1_000_000
  # How many of a trigger's runs its card lists, and the most it may ask for.
  @runs_listed 20
  @runs_most 100
  @name ~r/^[a-z0-9][a-z0-9-]{0,62}$/

  @doc """
  The person's own triggers across their teams, by team and name, each with its schedule,
  the next time it fires, its last run and how that went, and a run's budget.

  `session_id:` narrows it to the triggers a yes in that session made: what the session
  shows of the work it set going.
  """
  @spec list(User.t(), keyword()) :: map()
  def list(%User{} = user, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    from_session = Keyword.get(opts, :session_id)

    rows =
      for team <- teams(user),
          %ServicePrincipal{} = principal <- [own_principal(team, user)],
          trigger <- under(principal),
          made <- [Repo.get_by(Made, trigger_id: trigger.id)],
          is_nil(from_session) or (made && made.session_id == from_session),
          do: json(trigger, made, team, principal, now)

    %{"triggers" => rows, "most_per_team" => Proposals.max_per_person()}
  end

  @doc """
  One of the person's own triggers' runs, newest first, at most `limit` (20 unless asked,
  100 at most), each from its record: how it ended and why, what it published, its
  session and whether that is erased, and the note the first session is handed when the
  person continues there, in the shape a delegation's finish has. Theirs alone: the
  finish's parts are the run's words, which an administrator's listing leaves out.
  """
  @spec runs(User.t(), term(), term()) :: {:ok, map()} | {:error, Error.t()}
  def runs(%User{} = user, ref, limit \\ nil) do
    with {:ok, team, trigger, _principal} <- own(user, ref),
         {:ok, limit} <- limit_param(limit) do
      rows =
        for {run, session} <- Triggers.runs_of(trigger, limit) do
          run
          |> Triggers.run_json(session)
          |> Map.merge(%{
            "trigger" => trigger.name,
            "team" => team.name,
            "finish" => run.finish,
            "note" => Triggers.note(run, trigger)
          })
        end

      {:ok, %{"runs" => rows, "made_from_session" => Triggers.made_from(trigger)}}
    end
  end

  defp limit_param(nil), do: {:ok, @runs_listed}
  defp limit_param(n) when is_integer(n) and n > 0, do: {:ok, min(n, @runs_most)}
  defp limit_param(_n), do: invalid("limit", "limit is a whole number above 0")

  @doc "Switch one of the person's own triggers off (`false`) or on (`true`)."
  @spec switch(User.t(), term(), boolean()) :: {:ok, map()} | {:error, Error.t()}
  def switch(%User{} = user, ref, enabled) when is_boolean(enabled) do
    with {:ok, team, trigger, principal} <- own(user, ref),
         :ok <- not_held(user, "trigger.put", team, trigger),
         :ok <- may_switch_on(team, enabled),
         {:ok, switched} <-
           Triggers.put(team, %{"name" => trigger.name, "enabled" => enabled}, user.subject) do
      switched = keeping_yes(trigger, switched)
      {:ok, revision} = Triggers.revise(switched)

      detail =
        %{"enabled" => trigger.enabled}
        |> Audit.diff(%{"enabled" => switched.enabled})
        |> Map.merge(%{
          "via" => "own",
          "principal" => principal.subject,
          "__revision__" => revision.revision,
          "__revision_hash__" => revision.hash
        })

      {:ok, _} = Audit.record(user.subject, "trigger.put", "#{team.name}/#{trigger.name}", detail)
      {:ok, %{"trigger" => json(switched, team, principal, DateTime.utc_now())}}
    end
  end

  @doc "Remove one of the person's own triggers. Its runs go with it; their sessions do not."
  @spec delete(User.t(), term()) :: {:ok, map()} | {:error, Error.t()}
  def delete(%User{} = user, ref) do
    with {:ok, team, trigger, principal} <- own(user, ref),
         :ok <- removable(user, team, trigger) do
      detail = %{
        "via" => "own",
        "principal" => principal.subject,
        "enabled" => trigger.enabled,
        "source" => trigger.source,
        "profile" => trigger.profile
      }

      {:ok, _} =
        Audit.record(user.subject, "trigger.delete", "#{team.name}/#{trigger.name}", detail)

      :ok = Triggers.delete(trigger)

      if Gitops.triggers_held?(),
        do:
          Gitops.forget(
            GitopsTriggers.kind(),
            GitopsTriggers.resource_name(team.name, trigger.name)
          )

      {:ok, %{"team" => team.name, "name" => trigger.name, "deleted" => true}}
    end
  end

  @doc """
  Run one of the person's own triggers now, by their hand: one run of it, on its budget and
  under its terms, recorded among its runs and told at its end as a scheduled one is. Off,
  it is refused `forbidden`; with a run still going, `conflict` naming that run and its
  session, since a trigger of one's own runs one at a time. The person's own click less
  than a minute before is not refused: as an administrator's second click is, it is
  answered with the run the first made. Answers the run, its session and state, and the
  trigger as it now is.
  """
  @spec run(User.t(), term(), DateTime.t()) :: {:ok, map()} | {:error, Error.t()}
  def run(%User{} = user, ref, now \\ DateTime.utc_now()) do
    with {:ok, team, trigger, principal} <- own(user, ref),
         window = Triggers.by_hand_window(trigger, user.subject),
         :ok <- switched_on(team, trigger),
         :ok <- not_going(team, trigger, window, now) do
      {:ok, _} =
        Audit.record(user.subject, "trigger.own.run", "#{team.name}/#{trigger.name}", %{
          "window" => window,
          "via" => "own",
          "principal" => principal.subject
        })

      with {:ok, fired} <- Triggers.run_by_hand(trigger, user.subject, now) do
        {:ok,
         fired
         |> Triggers.fired_json()
         |> Map.take(["run", "session_id", "state"])
         |> Map.put("trigger", json(fired.trigger, team, principal, DateTime.utc_now()))}
      end
    end
  end

  defp switched_on(_team, %Trigger{enabled: true}), do: :ok

  defp switched_on(team, %Trigger{} = trigger),
    do:
      {:error,
       Error.new(:forbidden, %{
         trigger: "#{team.name}/#{trigger.name}",
         reason: "it is switched off; switch it on to run it"
       })}

  defp not_going(team, trigger, window, now) do
    case Triggers.going(trigger) do
      nil ->
        :ok

      run ->
        if Triggers.repeats?(run, window, now), do: :ok, else: going(team, trigger, run)
    end
  end

  defp going(team, trigger, run),
    do:
      {:error,
       Error.new(:conflict, %{
         trigger: "#{team.name}/#{trigger.name}",
         run: run.id,
         session_id: run.session_id,
         reason: "a run of it is still going, and a trigger of yours runs one at a time"
       })}

  @doc """
  Make, or edit, one of the person's own triggers in `team`: `name`, `profile`, `agent`,
  `cron` (five fields, UTC), `prompt`, `budget_micros`, `allow`, `notify_on_end`, whether
  the person is told on their own clients when a run ends, and `lifespan`, how long its
  runs' sessions last (`throwaway` unless the person keeps them, `normal` or `persistent`).
  An edit sends what changes and keeps the rest.

  A put of `lifespan` alone changes only that, on a rerun a yes made as on one the person
  put: keeping a run's sessions is the person's choice either way, and nothing else of a
  rerun is theirs to edit. A put of `connections` alone is the same for the connections.
  """
  @spec put(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def put(%User{} = user, %{"team" => _, "name" => _, "lifespan" => _} = params)
      when map_size(params) == 3,
      do: keep(user, params)

  def put(%User{} = user, %{"team" => _, "name" => _, "connections" => _} = params)
      when map_size(params) == 3,
      do: approve(user, params)

  def put(%User{} = user, params) when is_map(params) do
    with {:ok, team} <- team_param(user, params["team"]),
         {:ok, name} <- name_param(params["name"]),
         {:ok, existing} <- editable(team, user, name),
         :ok <- members_schedule(team),
         :ok <- room_for(team, user, existing),
         {:ok, fields} <- fields(user, team, params, existing),
         {:ok, said} <- said(user, fields["profile"], params),
         fields = Map.put(fields, "connections", names_of(said, existing)),
         :ok <- not_held_put(user, team, name, fields) do
      write(user, team, name, existing, fields, said)
    end
  end

  defp names_of({:say, names, _servers}, _existing), do: names
  defp names_of(:kept, nil), do: []
  defp names_of(:kept, %Trigger{connections: names}), do: names

  # The connections alone, on a rerun a yes made as on one the person put. Where a
  # repository holds the triggers the names are its, and only the yes is ours.
  defp approve(_user, %{"team" => team, "name" => name})
       when not is_binary(team) or not is_binary(name),
       do: invalid("name", "a trigger is named by its team's name and its own")

  defp approve(user, %{"team" => team, "name" => name} = params) do
    with {:ok, team, trigger, principal} <- own(user, "#{team}/#{name}"),
         {:ok, {:say, names, servers}} <- said(user, trigger.profile, params),
         :ok <- approvable(user, team, trigger, names),
         {:ok, changed} <- named(team, trigger, names, user) do
      said_to = say(changed, user, servers)
      audit_approval(user, team, trigger, said_to, principal)

      {:ok,
       %{"trigger" => json(said_to, team, principal, DateTime.utc_now()), "created" => false}}
    end
  end

  # Where the triggers are the repository's, a yes may name only what the resource names.
  defp approvable(user, team, trigger, names) do
    if Gitops.triggers_held?() and names -- trigger.connections != [],
      do: not_held(user, "trigger.put", team, trigger),
      else: :ok
  end

  # The trigger with the connections as asked: the resource's own where a repository holds
  # it, and otherwise put, revised and audited as any edit is.
  defp named(team, trigger, names, user) do
    if Gitops.triggers_held?() or names == trigger.connections do
      {:ok, trigger}
    else
      with {:ok, put} <-
             Triggers.put(
               team,
               %{"name" => trigger.name, "connections" => names},
               user.subject
             ) do
        {:ok, revision} = Triggers.revise(put)

        detail =
          %{"connections" => trigger.connections}
          |> Audit.diff(%{"connections" => put.connections})
          |> Map.merge(%{
            "via" => "own",
            "__revision__" => revision.revision,
            "__revision_hash__" => revision.hash
          })

        {:ok, _} = Audit.record(user.subject, "trigger.put", "#{team.name}/#{trigger.name}", detail)
        {:ok, put}
      end
    end
  end

  # What a put says about connections: nothing, which keeps what there is, or the names,
  # checked, with the servers they are as the profile has them now.
  defp said(user, profile, params) do
    case Map.fetch(params, "connections") do
      :error ->
        {:ok, :kept}

      {:ok, names} when is_list(names) ->
        if Enum.all?(names, &is_binary/1),
          do: servers(user, profile, Enum.sort(Enum.uniq(names))),
          else: connections_problem()

      {:ok, _other} ->
        connections_problem()
    end
  end

  defp connections_problem,
    do: invalid("connections", "connections is a list of server names")

  defp servers(user, profile, names) do
    by_name = Map.new(Connections.person_servers(profile), &{&1.name, &1})

    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, found} ->
      case connection(user, profile, by_name[name], name) do
        {:ok, server} -> {:cont, {:ok, [server | found]}}
        {:error, _} = refused -> {:halt, refused}
      end
    end)
    |> case do
      {:ok, found} -> {:ok, {:say, names, Enum.reverse(found)}}
      refused -> refused
    end
  end

  defp connection(_user, profile, nil, name),
    do:
      invalid(
        "connections",
        "#{profile} has no server called #{name} that acts as you"
      )

  defp connection(user, _profile, server, name) do
    case Connections.state(User.kms_name(user), server.slot) do
      {:ok, {:present, _at}} ->
        {:ok, server}

      {:ok, :absent} ->
        invalid("connections", "you have not connected #{name}; connect it first")

      {:error, _reason} ->
        {:error,
         Error.new(:unavailable, %{
           field: "connections",
           reason: "the key manager cannot be asked whether #{name} is connected; try again"
         })}
    end
  end

  # The yes as said now, or taken back where the list is empty.
  defp say(%Trigger{} = trigger, _user, []), do: store_yes(trigger, nil)

  defp say(%Trigger{} = trigger, user, servers),
    do: store_yes(trigger, Yes.new(trigger, user.subject, servers))

  defp store_yes(%Trigger{} = trigger, yes),
    do: trigger |> Trigger.yes_changeset(yes) |> Repo.update!()

  # A change by the owner that said nothing of the connections carries a yes that was in
  # force to the document it made. Switching it on or off changes no document.
  defp keeping_yes(%Trigger{} = before, %Trigger{} = after_) do
    if Yes.in_force?(before) and not Yes.in_force?(after_),
      do: store_yes(after_, Yes.carried(before.connections_yes, after_)),
      else: after_
  end

  # What was lent or taken back, as the trail reads it: server names only.
  defp audit_approval(user, team, before, trigger, principal) do
    named = fn
      %Trigger{connections_yes: %{"servers" => servers}} = t ->
        if Yes.in_force?(t), do: Enum.map(servers, & &1["server"]), else: []

      _none ->
        []
    end

    had = named.(before)
    has = named.(trigger)
    subject = "#{team.name}/#{trigger.name}"

    for {action, names} <- [
          {"trigger.connections.approve", if(has != [] and has != had, do: has, else: [])},
          {"trigger.connections.withdraw", had -- has}
        ],
        names != [] do
      {:ok, _} =
        Audit.record(user.subject, action, subject, %{
          "servers" => names,
          "via" => "own",
          "principal" => principal.subject
        })
    end

    :ok
  end

  # How long a trigger's runs' sessions last, alone: audited as a put of it, as a switch is.
  defp keep(_user, %{"team" => team, "name" => name}) when not is_binary(team) or not is_binary(name),
    do: invalid("name", "a trigger is named by its team's name and its own")

  defp keep(user, %{"team" => team, "name" => name, "lifespan" => lifespan}) do
    with {:ok, team, trigger, principal} <- own(user, "#{team}/#{name}"),
         {:ok, lifespan} <- lifespan_param(lifespan),
         :ok <- not_held(user, "trigger.put", team, trigger),
         {:ok, kept} <-
           Triggers.put(team, %{"name" => trigger.name, "lifespan" => lifespan}, user.subject) do
      kept = keeping_yes(trigger, kept)
      {:ok, revision} = Triggers.revise(kept)

      detail =
        %{"lifespan" => trigger.lifespan}
        |> Audit.diff(%{"lifespan" => kept.lifespan})
        |> Map.merge(%{
          "via" => "own",
          "principal" => principal.subject,
          "__revision__" => revision.revision,
          "__revision_hash__" => revision.hash
        })

      {:ok, _} = Audit.record(user.subject, "trigger.put", "#{team.name}/#{trigger.name}", detail)
      {:ok, %{"trigger" => json(kept, team, principal, DateTime.utc_now()), "created" => false}}
    end
  end

  defp team_param(user, team) when is_binary(team) do
    case Enum.find(teams(user), &(&1.name == team)) do
      nil ->
        {:error,
         Error.new(:not_found, %{team: team, reason: "you are in no team called #{team}"})}

      found ->
        {:ok, found}
    end
  end

  defp team_param(_user, _team), do: invalid("team", "team is a team's name")

  defp name_param(name) when is_binary(name) do
    if Regex.match?(@name, name), do: {:ok, name}, else: name_problem()
  end

  defp name_param(_name), do: name_problem()

  defp name_problem,
    do: invalid("name", "a name is lowercase letters, digits and dashes, at most 63")

  # A name the person holds is theirs to edit, unless a yes made it; a name somebody
  # else's trigger has is not theirs to take.
  defp editable(team, user, name) do
    case Triggers.get(team, name) do
      nil ->
        {:ok, nil}

      trigger ->
        mine = own_principal(team, user)

        cond do
          is_nil(mine) or mine.id != trigger.principal_id ->
            name_taken(
              team,
              name,
              "#{team.name} has a trigger called #{name} already, and it is not yours; choose another name"
            )

          Repo.exists?(from(m in Made, where: m.trigger_id == ^trigger.id)) ->
            name_taken(
              team,
              name,
              "#{name} reruns a report a session of yours published, and is switched off or removed, " <>
                "not edited; choose another name for a trigger of your own"
            )

          true ->
            {:ok, trigger}
        end
    end
  end

  defp name_taken(team, name, reason),
    do:
      {:error,
       Error.new(:conflict, %{field: "name", trigger: "#{team.name}/#{name}", reason: reason})}

  defp members_schedule(team) do
    if Ladder.resolve(team).members_may_schedule,
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, %{
           reason:
             "#{team.name} does not let members schedule; a team admin can make a trigger there"
         })}
  end

  # An edit takes no new slot; a new one needs one of the five.
  defp room_for(_team, _user, %Trigger{}), do: :ok

  defp room_for(team, user, nil) do
    most = Proposals.max_per_person()

    case Proposals.held(team, user) do
      n when n < most ->
        :ok

      n ->
        {:error,
         Error.new(:forbidden, %{
           limit: most,
           held: n,
           reason:
             "you hold #{n} triggers in #{team.name}, on or off, the most there may be; " <>
               "remove one to make another"
         })}
    end
  end

  # Each field as sent, or as the trigger being edited has it, checked as a whole.
  defp fields(user, team, params, existing) do
    kept = kept(existing)

    with {:ok, profile} <- profile_param(user, team, pick(params, kept, "profile")),
         {:ok, agent} <- agent_param(team, profile, pick(params, kept, "agent")),
         {:ok, cron} <- cron_param(pick(params, kept, "cron")),
         {:ok, prompt} <- prompt_param(pick(params, kept, "prompt")),
         {:ok, budget} <- budget_param(user, pick(params, kept, "budget_micros")),
         {:ok, allow} <- allow_param(profile, pick(params, kept, "allow")),
         {:ok, told} <- told_param(pick(params, kept, "notify_on_end")),
         {:ok, lifespan} <- lifespan_param(pick(params, kept, "lifespan")) do
      {:ok,
       %{
         "profile" => profile,
         "agent" => agent,
         "source" => %{"kind" => "schedule", "cron" => cron, "tz" => "UTC"},
         "prompt_template" => prompt,
         "terms" => %{"budget_micros" => budget, "approvals" => "deny", "allow" => allow},
         "visibility" => "team",
         "lifespan" => lifespan,
         "review" => "required",
         "notify" => [user.subject],
         "notify_on_end" => told,
         "concurrency" => 1
       }}
    end
  end

  defp kept(nil), do: %{}

  defp kept(%Trigger{} = trigger) do
    terms = trigger.terms || %{}

    %{
      "profile" => trigger.profile,
      "agent" => trigger.agent,
      "cron" => cron(trigger.source),
      "prompt" => trigger.prompt_template,
      "budget_micros" => terms["budget_micros"],
      "allow" => terms["allow"],
      "notify_on_end" => trigger.notify_on_end,
      "lifespan" => trigger.lifespan
    }
  end

  defp pick(params, kept, key),
    do: if(Map.has_key?(params, key), do: params[key], else: kept[key])

  defp profile_param(user, team, profile) when is_binary(profile) and profile != "" do
    if Identity.may_use?(user, profile, team),
      do: {:ok, profile},
      else:
        {:error,
         Error.new(:not_found, %{
           field: "profile",
           profile: profile,
           reason: "you start no sessions on #{profile} through #{team.name}"
         })}
  end

  defp profile_param(_user, _team, _profile), do: invalid("profile", "a trigger needs a profile")

  # The agent its runs start as: one the profile offers the team, or none, which is the
  # profile's default when a run starts.
  defp agent_param(_team, _profile, agent) when agent in [nil, ""], do: {:ok, nil}

  defp agent_param(team, profile, agent) when is_binary(agent) do
    %{agents: agents} = ProfileView.offering(profile, Identity.entitlements_for(team, profile))

    if agent in agents,
      do: {:ok, agent},
      else:
        {:error,
         Error.new(:invalid_params, %{
           field: "agent",
           agent: agent,
           agents: agents,
           reason: "#{profile} offers no agent called #{agent}" <> offered(agents)
         })}
  end

  defp agent_param(_team, _profile, _agent), do: invalid("agent", "agent is a name")

  defp offered([]), do: ""
  defp offered(agents), do: "; it offers #{Enum.join(agents, ", ")}"

  defp cron_param(cron) when is_binary(cron) do
    case Cron.parse(cron) do
      {:ok, _} -> {:ok, String.trim(cron)}
      {:error, reason} -> invalid("cron", "the schedule is not readable: #{reason}")
    end
  end

  defp cron_param(_cron),
    do:
      invalid(
        "cron",
        "a schedule is five fields in UTC, such as 0 6 * * 1 for Mondays at 06:00"
      )

  defp prompt_param(prompt) when is_binary(prompt) do
    if String.trim(prompt) != "" and byte_size(prompt) <= @max_prompt_bytes,
      do: {:ok, prompt},
      else: prompt_problem()
  end

  defp prompt_param(_prompt), do: prompt_problem()

  defp prompt_problem,
    do: invalid("prompt", "the prompt is text of 1 to #{@max_prompt_bytes} bytes")

  # As a yes may give a run, and never more than the person may spend in all.
  defp budget_param(user, nil), do: budget_param(user, @default_budget_micros)

  defp budget_param(%User{budget_micros: own}, micros) when is_integer(micros) do
    most = Proposals.max_budget_micros()

    cond do
      micros < 1 or micros > most ->
        invalid("budget_micros", "a run's budget is 1 to #{most} micros")

      is_integer(own) and micros > own ->
        invalid("budget_micros", "a run's budget is at most your own, #{own} micros")

      true ->
        {:ok, micros}
    end
  end

  defp budget_param(_user, _micros),
    do: invalid("budget_micros", "a run's budget is a whole number of micros")

  defp allow_param(_profile, nil), do: {:ok, []}

  defp allow_param(profile, allow) do
    with nil <- Triggers.allow_problem(allow),
         nil <- Proposals.refused_rule(profile, allow) do
      {:ok, Enum.uniq(allow)}
    else
      {rule, sentence} ->
        {:error,
         Error.new(:invalid_params, %{field: "allow", rule: rule, reason: "#{rule}: #{sentence}"})}

      reason when is_binary(reason) ->
        invalid("allow", reason)
    end
  end

  defp told_param(nil), do: {:ok, false}
  defp told_param(told) when is_boolean(told), do: {:ok, told}
  defp told_param(_told), do: invalid("notify_on_end", "notify_on_end is true or false")

  # How long its runs' sessions last: throwaway unless the person keeps them.
  defp lifespan_param(nil), do: {:ok, %Trigger{}.lifespan}

  defp lifespan_param(lifespan) do
    if lifespan in Lifespan.words(),
      do: {:ok, lifespan},
      else: invalid("lifespan", "lifespan is throwaway, normal or persistent")
  end

  defp invalid(field, reason),
    do: {:error, Error.new(:invalid_params, %{field: field, reason: reason})}

  # Where a repository holds the triggers nothing is made: the refusal carries the resource to commit, as a
  # proposal's yes hands it over, and the attempt is audited.
  defp not_held_put(user, team, name, fields) do
    if Gitops.triggers_held?() do
      full = "#{team.name}/#{name}"

      {:ok, _} =
        Audit.record(user.subject, "trigger.put", full, %{
          "outcome" => "refused",
          "reason" => "managed_by_gitops",
          "via" => "own"
        })

      trigger = %Trigger{
        team: team,
        name: name,
        principal_id: nil,
        enabled: true,
        profile: fields["profile"],
        agent: fields["agent"],
        source: fields["source"],
        prompt_template: fields["prompt_template"],
        terms: fields["terms"],
        visibility: fields["visibility"],
        lifespan: fields["lifespan"],
        review: fields["review"],
        notify: fields["notify"],
        notify_on_end: fields["notify_on_end"],
        concurrency: fields["concurrency"],
        connections: fields["connections"]
      }

      notes = [
        "Triggers on this plane are kept in a repository: commit this file there.",
        "spec.principal is a principal of #{team.name}'s that a team admin names; this file names none."
      ]

      error = Gitops.held(GitopsTriggers.kind(), full)

      handed =
        Map.merge(error.data, %{
          yaml: Gitops.yaml(GitopsTriggers.manifest(trigger), notes),
          path: "triggers/#{team.name}/#{name}.yaml"
        })

      {:error, %{error | data: handed}}
    else
      :ok
    end
  end

  defp write(user, team, name, existing, fields, said) do
    attrs =
      fields
      |> Map.put("name", name)
      |> Map.merge(if(existing, do: %{}, else: %{"enabled" => true}))

    Repo.transaction(fn ->
      with {:ok, principal} <- Proposals.own_principal(team, user, fields["profile"], "own"),
           {:ok, trigger} <-
             Triggers.put(team, Map.put(attrs, "principal", principal.subject), user.subject) do
        trigger = yes_after(existing, trigger, user, said)
        audit_put(user, team, name, existing, trigger, principal)
        audit_approval(user, team, existing || %Trigger{}, trigger, principal)
        {trigger, principal}
      else
        {:error, %Error{} = error} -> Repo.rollback(error)
      end
    end)
    |> case do
      {:ok, {trigger, principal}} ->
        {:ok,
         %{
           "trigger" => json(trigger, team, principal, DateTime.utc_now()),
           "created" => is_nil(existing)
         }}

      {:error, %Error{} = error} ->
        {:error, error}
    end
  end

  # The yes after a put of the whole trigger: what the put said, or else the one that was
  # in force carried to the new document.
  defp yes_after(_existing, trigger, user, {:say, _names, servers}),
    do: say(trigger, user, servers)

  defp yes_after(nil, trigger, _user, :kept), do: trigger
  defp yes_after(existing, trigger, _user, :kept), do: keeping_yes(existing, trigger)

  defp audit_put(user, team, name, existing, trigger, principal) do
    {:ok, revision} = Triggers.revise(trigger)

    detail =
      if(existing, do: comparable(existing), else: %{})
      |> Audit.diff(comparable(trigger))
      |> Map.merge(%{
        "via" => "own",
        "principal" => principal.subject,
        "__revision__" => revision.revision,
        "__revision_hash__" => revision.hash
      })

    {:ok, _} = Audit.record(user.subject, "trigger.put", "#{team.name}/#{name}", detail)
  end

  defp comparable(%Trigger{} = trigger) do
    %{
      "profile" => trigger.profile,
      "agent" => trigger.agent,
      "source" => trigger.source,
      "prompt_template" => trigger.prompt_template,
      "terms" => trigger.terms,
      "notify_on_end" => trigger.notify_on_end,
      "lifespan" => trigger.lifespan,
      "connections" => trigger.connections
    }
  end

  # -- whose ------------------------------------------------------------------------

  defp teams(%User{kind: kind}) when kind in ["service", "breakglass"], do: []
  defp teams(%User{} = user), do: Identity.teams_for(user)

  # The principal a yes makes for this person in the team, where it is theirs.
  defp own_principal(%Team{} = team, %User{subject: subject}) do
    case Principals.get(Proposals.own_subject(team.name, subject)) do
      %ServicePrincipal{sponsor_subject: ^subject} = principal -> principal
      _ -> nil
    end
  end

  defp under(%ServicePrincipal{id: id}),
    do: Repo.all(from(t in Trigger, where: t.principal_id == ^id, order_by: t.name))

  defp own(user, ref) do
    teams = teams(user)

    with {:ok, trigger} <- Triggers.named(ref, Enum.map(teams, & &1.id)) do
      team = Enum.find(teams, &(&1.id == trigger.team_id))

      case own_principal(team, user) do
        %ServicePrincipal{id: id} = principal when id == trigger.principal_id ->
          {:ok, team, trigger, principal}

        mine ->
          {:error, not_yours(team, trigger, mine, user)}
      end
    end
  end

  defp not_yours(team, trigger, mine, user) do
    runs_as =
      case Principals.fetch(trigger.principal_id) do
        %ServicePrincipal{subject: subject} -> subject
        nil -> "no principal"
      end

    own = (mine && mine.subject) || Proposals.own_subject(team.name, user.subject)

    Error.new(:forbidden, %{
      trigger: "#{team.name}/#{trigger.name}",
      principal: runs_as,
      reason:
        "#{team.name}/#{trigger.name} runs as #{runs_as}, not as your own principal #{own}; " <>
          "a team admin of #{team.name} switches it off or removes it"
    })
  end

  # -- what a repository holds --------------------------------------------------------

  defp not_held(user, action, team, trigger) do
    if Gitops.triggers_held?() do
      name = "#{team.name}/#{trigger.name}"

      {:ok, _} =
        Audit.record(user.subject, action, name, %{
          "outcome" => "refused",
          "reason" => "managed_by_gitops",
          "via" => "own"
        })

      {:error, Gitops.held(GitopsTriggers.kind(), name)}
    else
      :ok
    end
  end

  # As an administrator's removal: a row the cluster has no resource for is nothing the
  # repository holds, and goes.
  defp removable(user, team, trigger) do
    resource = GitopsTriggers.resource_name(team.name, trigger.name)

    if Gitops.triggers_held?() and
         match?(%{problem: "missing"}, Gitops.report(GitopsTriggers.kind(), resource)),
       do: :ok,
       else: not_held(user, "trigger.delete", team, trigger)
  end

  # Switching one on again is scheduling, which a team may have stopped its members doing
  # since; switching one off never is.
  defp may_switch_on(_team, false), do: :ok

  defp may_switch_on(team, true) do
    if Ladder.resolve(team).members_may_schedule,
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, %{
           reason:
             "#{team.name} does not let members schedule, so a trigger of yours there stays off"
         })}
  end

  @doc "The person's own triggers that name a connection: which they are and what they name."
  @spec naming_connections(User.t()) :: [
          %{team: String.t(), name: String.t(), profile: String.t(), connections: [String.t()]}
        ]
  def naming_connections(%User{} = user) do
    for team <- teams(user),
        %ServicePrincipal{} = principal <- [own_principal(team, user)],
        %Trigger{connections: [_ | _]} = trigger <- under(principal),
        do: %{
          team: team.name,
          name: trigger.name,
          profile: trigger.profile,
          connections: trigger.connections
        }
  end

  @doc """
  The person an own trigger is theirs for: its principal is the one a yes makes for its
  sponsor in the trigger's team. `nil` for any other trigger.
  """
  @spec owner_of(Trigger.t()) :: String.t() | nil
  def owner_of(%Trigger{principal_id: id, team_id: team_id}) do
    with %ServicePrincipal{sponsor_subject: sponsor, subject: subject}
         when is_binary(sponsor) <- Principals.fetch(id),
         %Team{name: team} <- Identity.fetch_team(team_id),
         true <- subject == Proposals.own_subject(team, sponsor) do
      sponsor
    else
      _not_own -> nil
    end
  end

  # Whether its runs are the owner's alone: it names connections, or it reruns files such a
  # run held.
  defp private_runs?(%Trigger{connections: [_ | _]}), do: true

  defp private_runs?(%Trigger{id: id}) do
    Repo.exists?(
      from(m in Made,
        join: s in Session,
        on: s.id == coalesce(m.head_session_id, m.session_id),
        where: m.trigger_id == ^id and not is_nil(s.private_to)
      )
    )
  end

  # -- rendering ----------------------------------------------------------------------

  defp json(%Trigger{} = trigger, %Team{} = team, principal, now),
    do: json(trigger, Repo.get_by(Made, trigger_id: trigger.id), team, principal, now)

  defp json(%Trigger{} = trigger, made, %Team{} = team, principal, now) do
    %{
      # `rerun` where a yes made it, `own` where the person put it; an own one carries what
      # a put takes, so a screen can edit it.
      "kind" => if(made, do: "rerun", else: "own"),
      "id" => trigger.id,
      "team" => team.name,
      "name" => trigger.name,
      "principal" => principal.subject,
      "enabled" => trigger.enabled,
      "source" => trigger.source,
      "cron" => cron(trigger.source),
      "next_run_at" => next_run(trigger, now),
      "last_run" => last_run(trigger),
      "budget_micros" => get_in(trigger.terms || %{}, ["budget_micros"]),
      "profile" => trigger.profile,
      "notify_on_end" => trigger.notify_on_end,
      # How long its runs' sessions last, which the person may change on either kind.
      "lifespan" => trigger.lifespan,
      # The servers its runs may use as the person, each with whether their yes is in force.
      "connections" => Yes.listed(trigger),
      "private_runs" => private_runs?(trigger),
      # The session whose yes made it and the artifact it reruns, where a yes made it.
      "session_id" => made && made.session_id,
      "artifact_id" => made && made.artifact_id,
      # The session and archive the next run starts on a copy of the files of, or null.
      "starts_from" => starts_from(Chain.next(made))
    }
    |> Map.merge(if(made, do: %{}, else: put_fields(trigger)))
  end

  defp starts_from({session, seq}), do: %{"session_id" => session, "seq" => seq}
  defp starts_from(nil), do: nil

  defp put_fields(%Trigger{} = trigger) do
    %{
      "agent" => trigger.agent,
      "prompt" => trigger.prompt_template,
      "allow" => get_in(trigger.terms || %{}, ["allow"]) || []
    }
  end

  defp cron(%{"kind" => "schedule", "cron" => cron}) when is_binary(cron), do: cron
  defp cron(_source), do: nil

  # Only a trigger that is on and has a schedule fires next by itself.
  defp next_run(%Trigger{enabled: true, source: source}, now) do
    with cron when is_binary(cron) <- cron(source),
         {:ok, parsed} <- Cron.parse(cron),
         %DateTime{} = at <- Cron.next(parsed, now) do
      DateTime.to_iso8601(at)
    else
      _ -> nil
    end
  end

  defp next_run(%Trigger{}, _now), do: nil

  defp last_run(%Trigger{id: id}) do
    case Repo.one(
           from(r in Run, where: r.trigger_id == ^id, order_by: [desc: r.fired_at], limit: 1)
         ) do
      nil ->
        nil

      run ->
        session = run.session_id && Sessions.get(run.session_id)

        # How it went from its record, which outlives its session.
        run
        |> Triggers.run_json(session)
        |> Map.take(
          ~w(fired_at state session_id reason outcome ended_at artifact_id artifact_version session_erased started_from actions problems)
        )
        |> Map.merge(%{"kind" => run.kind})
    end
  end
end
