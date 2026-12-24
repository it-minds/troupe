defmodule Troupe.Plane.Proposals do
  @moduledoc """
  The plane's half of what the harness proposes in a pod session (#1208): whether a pod may
  make a proposal, a person's "never for this", and the owner's yes to a trigger.

  **Whether.** A pod asks before it proposes (`check/2`, over its control link): a team
  session a person started, in a team whose `members_may_schedule` resolves on, whose owner
  is an active person who has not said never for the proposal's key, holds fewer than
  five triggers under their own principal in the team (reruns and the ones they put
  themselves alike, on or off), and has no trigger that already reruns the
  artifact. The answer adds what only the plane knows to the draft (whom to tell, the
  visibility the session has now), says `gitops` where triggers are a repository's, and
  `unavailable` with a sentence where the profile asks before or denies a tool the run would
  need, so the card does not offer a run that would stop at it.

  The same check answers a proposal the rule drafted at a rest and one the person asked the
  agent for (`propose_rerun`), so both are refused in the same words; a schedule the
  scheduler cannot read is refused too.

  **Never.** Kept per person per kind and key (`proposal_declines`), whichever session it
  was said in.

  **Asked.** Each proposal a pod made and each `later` or `never` it heard is kept in the
  audit trail under the session (`record/2`), a yes where it is carried out, so
  `admin.sessions.list` says whether a session was asked and what was answered (`asked/1`).

  **Yes.** `accept/5`, for the session's owner with their own token: the proposal is read
  from the pod, which holds it in the session's log, so the trigger is what the harness
  drafted from what the session did, with only the schedule, the prompt and the budget the
  owner may change. It makes or reuses the owner's own principal in the session's team,
  sponsored by them (so a run spends their budget and stops when they leave), the trigger as
  the team's row under it, an `edit` grant for the principal on an artifact the owner owns
  alone, and tells the pod, which writes `proposal_answered`. The row of the yes keeps
  where the first run starts, the session's files as the pod stored them. On a gitops plane
  whose repository holds the triggers it makes no trigger and answers the `Trigger` resource
  to commit, keeping those files under the trigger's name.
  """

  import Ecto.Query

  alias Troupe.Plane.{Artifacts, Audit, Fleet, Gitops, Identity, Principals, Repo, Triggers}
  alias Troupe.Plane.Artifacts.{Artifact, People}
  alias Troupe.Plane.Control.Router
  alias Troupe.Plane.Fleet.Extends
  alias Troupe.Plane.Gitops.Triggers, as: GitopsTriggers
  alias Troupe.Plane.Identity.{ServicePrincipal, Team, User}
  alias Troupe.Plane.Proposals.{Decline, Made}
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Settings.Ladder
  alias Troupe.Plane.Triggers.{Cron, Own, Trigger}
  alias Troupe.Protocol.{Error, PermissionRule}

  @max_per_person 5
  @default_budget_micros 1_000_000
  @max_budget_micros 50_000_000

  @doc """
  How many triggers a person may hold in one team under their own principal: the reruns a
  yes made and the ones they put themselves, on or off alike.
  """
  @spec max_per_person() :: pos_integer()
  def max_per_person, do: @max_per_person

  @doc "The most one run of a person's own trigger may spend, in micros."
  @spec max_budget_micros() :: pos_integer()
  def max_budget_micros, do: @max_budget_micros

  # -- whether ------------------------------------------------------------------

  @doc """
  Whether the pod holding `session` may propose `proposal` (`kind`, `key`, `draft`), and how
  a yes would be carried out: `%{"propose" => true, "mode" => ..., "draft" => ...}`, or
  `%{"propose" => false, "reason" => ...}` saying why not.
  """
  @spec check(Session.t(), map()) :: map()
  def check(
        %Session{} = session,
        %{"kind" => "trigger", "key" => "artifact:" <> artifact} = proposal
      ) do
    with {:ok, team, owner} <- schedulable(session),
         :ok <- not_declined(owner, "trigger", proposal["key"]),
         :ok <- not_rerun(artifact),
         :ok <- under_cap(team, owner),
         draft = proposal["draft"] || %{},
         :ok <- readable(draft) do
      added = %{
        "starts_from" => "session",
        "notify" => [owner.subject],
        "visibility" => if(session.visibility == "team", do: "team", else: "private")
      }

      case forbidden(
             session.profile,
             get_in(draft, ["terms", "allow"]) || [],
             draft["commands"] || []
           ) do
        nil ->
          %{
            "propose" => true,
            "mode" => if(Gitops.triggers_held?(), do: "gitops", else: "direct"),
            "draft" => added
          }

        reason ->
          %{"propose" => true, "mode" => "unavailable", "reason" => reason, "draft" => added}
      end
    else
      {:no, reason} -> %{"propose" => false, "reason" => reason}
    end
  end

  def check(%Session{}, _proposal),
    do: %{"propose" => false, "reason" => "the plane knows no such proposal"}

  # The schedule a draft runs on, read as the scheduler reads it: the person may have named
  # cron to the agent, which nothing on the pod checks.
  defp readable(%{"source" => %{"cron" => cron}}) when is_binary(cron) do
    case Cron.parse(cron) do
      {:ok, _} -> :ok
      {:error, reason} -> {:no, "the schedule #{cron} is not readable: #{reason}"}
    end
  end

  defp readable(_draft), do: :ok

  defp schedulable(%Session{kind: "private"}),
    do: {:no, "a session on a computer has no schedule here"}

  defp schedulable(%Session{origin: %{"kind" => kind}}) when kind != "user",
    do: {:no, "a session something other than a person started already recurs"}

  defp schedulable(%Session{team_id: nil}), do: {:no, "the session has no team to schedule in"}

  defp schedulable(%Session{} = session) do
    with %Team{} = team <- Identity.fetch_team(session.team_id),
         true <-
           Ladder.resolve(team).members_may_schedule ||
             {:no, "#{team.name} does not let members schedule"},
         %User{active: true, kind: kind} = owner when kind != "service" <-
           Identity.get_user(session.owner_subject) do
      {:ok, team, owner}
    else
      {:no, _} = no -> no
      _ -> {:no, "the session has no person to schedule for"}
    end
  end

  defp not_declined(%User{id: id}, kind, key) do
    if Repo.exists?(
         from(d in Decline, where: d.user_id == ^id and d.kind == ^kind and d.key == ^key)
       ),
       do: {:no, "the person said never for #{key}"},
       else: :ok
  end

  # A row waiting for a commit reruns nothing yet.
  defp not_rerun(artifact) do
    if Repo.exists?(
         from(m in Made, where: m.artifact_id == ^artifact and not is_nil(m.trigger_id))
       ),
      do: {:no, "a trigger already reruns #{artifact}"},
      else: :ok
  end

  defp under_cap(team, owner) do
    case held(team, owner) do
      n when n < @max_per_person ->
        :ok

      n ->
        {:no,
         "#{owner.subject} holds #{n} triggers turned on in #{team.name}, the most there may be"}
    end
  end

  @doc """
  How many triggers `owner` holds in `team` under their own sponsored principal: every one,
  on or off, whether a yes made it or they put it themselves.
  """
  @spec held(Team.t(), User.t()) :: non_neg_integer()
  def held(%Team{id: team_id} = team, %User{subject: subject}) do
    case Principals.get(own_subject(team.name, subject)) do
      %ServicePrincipal{id: id, sponsor_subject: ^subject} ->
        Repo.aggregate(
          from(t in Trigger, where: t.team_id == ^team_id and t.principal_id == ^id),
          :count
        )

      _none ->
        0
    end
  end

  # The first tool the run would need that the profile, or one it extends, asks about or
  # denies, in a sentence; `nil` where it asks about none. A rule of the profile's beats
  # the trigger's own, so a run would stop there with nobody to ask.
  defp forbidden(profile_name, allow, commands) do
    case refused_rule(profile_name, allow, commands) do
      {_wanted, sentence} -> sentence
      nil -> nil
    end
  end

  @doc """
  The first of `allow` that the profile `profile_name`, or one it extends, asks before or
  denies, with a sentence saying so: `{rule, sentence}`, or `nil` where it asks about none.
  A run under `approvals: deny` would stop at that rule with nobody to answer.

  With `commands`, the shell commands a run is expected to run, a profile rule narrower than
  an allowed program (`npm publish` beside `npm`) refuses only where a command matches it; it
  still holds in the run. Without, any overlap refuses.
  """
  @spec refused_rule(String.t() | nil, [String.t()], [String.t()] | nil) ::
          {String.t(), String.t()} | nil
  def refused_rule(profile_name, allow, commands \\ nil) do
    rules =
      case profile_name && Fleet.get_profile(profile_name) do
        nil -> []
        profile -> Extends.rules(profile)
      end

    Enum.find_value(allow, fn wanted ->
      case forbids(rules, wanted, commands) do
        nil -> nil
        sentence -> {wanted, sentence}
      end
    end)
  end

  defp forbids(rules, wanted, commands) do
    with {:ok, want} <- PermissionRule.parse(wanted),
         %{"action" => action, "rule" => text, "profile" => from} <-
           Enum.find(
             rules,
             &(&1["action"] in ["ask", "deny"] and covers?(&1["rule"], want, commands))
           ) do
      verb = if action == "deny", do: "denies", else: "asks before"

      "the profile #{from} #{verb} #{text}, which a run needs and nobody is there to answer; " <>
        "an administrator of the profile can allow it, or a team admin can make the trigger by hand"
    else
      _ -> nil
    end
  end

  defp covers?(text, want, commands) do
    case PermissionRule.parse(text) do
      {:ok, %{tool: tool, pattern: nil}} ->
        tool == want.tool

      {:ok, %{tool: "shell", pattern: pattern}} when is_list(commands) ->
        want.tool == "shell" and overlaps_run?(pattern, want.pattern, commands)

      {:ok, %{tool: tool, pattern: pattern}} ->
        tool == want.tool and overlaps?(pattern, want.pattern)

      _ ->
        false
    end
  end

  defp overlaps?(_theirs, nil), do: true

  defp overlaps?(theirs, ours) do
    theirs = String.trim_trailing(theirs, "*") |> String.trim()
    String.starts_with?(ours, theirs) or String.starts_with?(theirs, ours)
  end

  # A profile rule that covers ours refuses; one narrower than ours only where a command
  # the run is expected to run matches it.
  defp overlaps_run?(_theirs, nil, _commands), do: true

  defp overlaps_run?(theirs, ours, commands) do
    stem = String.trim_trailing(theirs, "*") |> String.trim()

    cond do
      String.starts_with?(ours, stem) -> true
      not String.starts_with?(stem, ours) -> false
      true -> Enum.any?(commands, &command_matches?(theirs, stem, &1))
    end
  end

  defp command_matches?(theirs, stem, command) do
    if String.ends_with?(theirs, "*") and not String.ends_with?(theirs, " *"),
      do: String.starts_with?(command, stem),
      else: command == stem or String.starts_with?(command, stem <> " ")
  end

  # -- never ----------------------------------------------------------------------

  @doc "Keep the owner of `session`'s never for `kind` and `key`."
  @spec never(Session.t(), String.t(), String.t()) :: :ok | {:error, Error.t()}
  def never(%Session{} = session, kind, key) when is_binary(kind) and is_binary(key) do
    case Identity.get_user(session.owner_subject) do
      %User{id: id} = owner when is_binary(id) ->
        Repo.insert_all(
          Decline,
          [
            %{
              user_id: id,
              kind: kind,
              key: key,
              session_id: session.id,
              inserted_at: DateTime.utc_now()
            }
          ],
          on_conflict: :nothing,
          conflict_target: [:user_id, :kind, :key]
        )

        {:ok, _} =
          Audit.record(owner.subject, "proposal.never", key, %{
            "kind" => kind,
            "session" => session.id
          })

        :ok

      _nobody ->
        {:error, Error.new(:forbidden, %{reason: "the session has no person to keep it for"})}
    end
  end

  def never(_session, _kind, _key),
    do: {:error, Error.new(:invalid_params, %{reason: "kind and key are text"})}

  # -- the audit trail ------------------------------------------------------------

  @doc """
  What the pod holding `session` says happened to one of its proposals, kept in the audit
  trail under the session, as its owner: `made` (`proposal.made`, with `id`, `kind`, `key`,
  `mode` and `by`, `rule` or `request`) or `answered` `later` or `never` (`proposal.answer`).
  A yes is recorded where it is carried out, here (`accept/4`).
  """
  @spec record(Session.t(), map()) :: :ok | {:error, Error.t()}
  def record(%Session{} = session, %{"event" => event, "id" => id, "key" => key} = params)
      when event in ["made", "answered"] and is_binary(id) and is_binary(key) do
    detail =
      case event do
        "made" -> Map.take(params, ~w(id kind key mode by))
        "answered" -> Map.take(params, ~w(id kind key decision))
      end

    if event == "answered" and params["decision"] not in ["later", "never"] do
      {:error,
       Error.new(:invalid_params, %{reason: "an answer recorded from a pod is later or never"})}
    else
      action = if event == "made", do: "proposal.made", else: "proposal.answer"
      {:ok, _} = Audit.record(session.owner_subject, action, session.id, detail, kind: "session")
      :ok
    end
  end

  def record(%Session{}, _params),
    do:
      {:error,
       Error.new(:invalid_params, %{
         reason: "event is made or answered, with the proposal's id and key"
       })}

  @doc """
  Whether each of `session_ids` was asked, from the audit trail: by session, its proposals
  oldest first, each `%{id, key, at, mode, by, answer, answered_at}`, `answer` `accepted`,
  `later`, `never` or `nil` for one nobody answered. A session never asked is absent.
  """
  @spec asked([String.t()]) :: %{String.t() => [map()]}
  def asked([]), do: %{}

  def asked(session_ids) do
    from(e in Audit.Event,
      where:
        e.subject_kind == "session" and e.subject_id in ^session_ids and
          e.action in ["proposal.made", "proposal.answer"],
      order_by: [asc: e.occurred_at, asc: e.id],
      select: {e.subject_id, e.action, e.detail, e.occurred_at}
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn
      {sid, "proposal.made", detail, at}, acc ->
        made = %{
          id: detail["id"],
          key: detail["key"],
          at: at,
          mode: detail["mode"],
          by: detail["by"],
          answer: nil,
          answered_at: nil
        }

        Map.update(acc, sid, [made], &(&1 ++ [made]))

      {sid, "proposal.answer", detail, at}, acc ->
        Map.update(acc, sid, [], &Enum.map(&1, fn one -> answered(one, detail, at) end))
    end)
  end

  # The first answer to a proposal is its answer; another for the same id changes nothing.
  defp answered(%{id: id, answer: nil} = one, %{"id" => id} = detail, at),
    do: %{one | answer: detail["decision"], answered_at: at}

  defp answered(one, _detail, _at), do: one

  # -- yes ------------------------------------------------------------------------

  @doc """
  The owner's yes to the proposal `id` of `session`, with the fields they changed
  (`edits`: `cron`, `prompt_template`, `budget_micros`). Answers what was made, `{team,
  name, url, artifact_url, edited}`, or where a repository holds the triggers `{yaml, path,
  edited}`. With `run_now?` the trigger made is run once, by the owner's hand, and the
  answer says which run, or why none started; the trigger stays on either way.
  """
  @spec accept(User.t(), Session.t(), String.t(), map(), boolean()) ::
          {:ok, map()} | {:error, Error.t()}
  def accept(user, session, id, edits, run_now? \\ false)

  def accept(%User{} = user, %Session{} = session, id, edits, run_now?) when is_binary(id) do
    with {:ok, worker} <- running(session),
         {:ok, proposal, seq} <- held_by_pod(worker, session, id),
         {:ok, team, owner} <- yes_allowed(session, proposal, user),
         {:ok, draft, edited} <- edited(proposal["draft"], edits || %{}) do
      head = head_of(draft, session, seq)

      answered =
        if Gitops.triggers_held?(),
          do: handed_over(worker, session, team, id, draft, edited, user, head),
          else: made(worker, session, team, owner, draft, edited, yes(id, head, run_now? && user))

      with {:ok, result} <- answered do
        {:ok, _} =
          Audit.record(
            session.owner_subject,
            "proposal.answer",
            session.id,
            %{
              "id" => id,
              "kind" => proposal["kind"],
              "key" => proposal["key"],
              "decision" => "accepted",
              "made" => if(result["yaml"], do: "file", else: "trigger"),
              "run_now" => run_now?
            },
            kind: "session"
          )

        answered
      end
    end
  end

  def accept(_user, _session, _id, _edits, _run_now),
    do: {:error, Error.new(:invalid_params, %{missing: "id"})}

  # Where the first run starts: the session, the archive the pod stored, and now. None for a
  # card from before reruns carried files.
  defp head_of(%{"starts_from" => _}, session, seq) when is_integer(seq),
    do: %{head_session_id: session.id, head_seq: seq, head_published_at: DateTime.utc_now()}

  defp head_of(_draft, _session, _seq), do: nil

  defp running(%Session{worker_id: nil}),
    do:
      {:error,
       Error.new(:conflict, %{
         reason: "the session is asleep; open it again and turn this on from there"
       })}

  defp running(%Session{worker_id: worker_id}) do
    case Fleet.get_worker(worker_id) do
      nil ->
        {:error,
         Error.new(:conflict, %{
           reason: "the session is asleep; open it again and turn this on from there"
         })}

      worker ->
        {:ok, worker}
    end
  end

  defp held_by_pod(worker, session, id) do
    case Router.push(
           worker,
           "session.proposal.get",
           %{"session_id" => session.id, "epoch" => session.epoch, "id" => id},
           120_000
         ) do
      {:ok, %{"proposal" => %{"kind" => "trigger", "draft" => %{} = draft} = proposal} = answer} ->
        files(draft, proposal, answer["workspace_seq"])

      {:ok, _other} ->
        {:error,
         Error.new(:not_found, %{id: id, reason: "the session has no open proposal #{id}"})}

      {:error, %{"message" => "unavailable", "data" => %{"reason" => reason}}} ->
        {:error, Error.new(:unavailable, %{reason: reason})}

      {:error, %{"data" => %{"reason" => reason}}} ->
        {:error, Error.new(:not_found, %{id: id, reason: reason})}

      {:error, _unreachable} ->
        {:error,
         Error.new(:unavailable, %{reason: "the session's pod could not be reached; try again"})}
    end
  end

  # A draft that starts from the session's files is made only with the archive that holds
  # them.
  defp files(%{"starts_from" => _}, _proposal, seq) when not is_integer(seq),
    do:
      {:error,
       Error.new(:conflict, %{
         reason:
           "this session's pod is from before reruns carried files; let the session sleep, " <>
             "open it again and turn this on"
       })}

  defp files(_draft, proposal, seq), do: {:ok, proposal, seq}

  # Checked again at the yes: the team's switch, a never since, the cap, what reruns now.
  defp yes_allowed(session, proposal, user) do
    case check(session, Map.take(proposal, ["kind", "key", "draft"])) do
      %{"propose" => true, "mode" => "unavailable", "reason" => reason} ->
        {:error, Error.new(:forbidden, %{reason: reason})}

      %{"propose" => true} ->
        with {:ok, team, owner} <- schedulable(session),
             do: {:ok, team, %{owner | display_name: owner.display_name || user.display_name}}

      %{"reason" => reason} ->
        {:error, Error.new(:forbidden, %{reason: reason})}
    end
  end

  # The draft as the owner changed it: a schedule the scheduler reads, a prompt within a
  # trigger's, a budget within reason. Nothing else of it is theirs to change here: the
  # tools a run is allowed are what the session used.
  defp edited(draft, edits) do
    with {:ok, draft, a} <- edit_cron(draft, edits["cron"]),
         {:ok, draft, b} <- edit_prompt(draft, edits["prompt_template"]),
         {:ok, draft, c} <- edit_budget(draft, edits["budget_micros"]) do
      {:ok, draft, a ++ b ++ c}
    end
  end

  defp edit_cron(draft, nil), do: {:ok, draft, []}

  defp edit_cron(draft, cron) when is_binary(cron) do
    case Cron.parse(cron) do
      {:ok, _} ->
        same? = get_in(draft, ["source", "cron"]) == cron
        {:ok, put_in(draft, ["source", "cron"], cron), if(same?, do: [], else: ["cron"])}

      {:error, reason} ->
        {:error,
         Error.new(:invalid_params, %{
           field: "cron",
           reason: "the schedule is not readable: #{reason}"
         })}
    end
  end

  defp edit_cron(_draft, _other),
    do: {:error, Error.new(:invalid_params, %{field: "cron", reason: "cron is text"})}

  defp edit_prompt(draft, nil), do: {:ok, draft, []}

  defp edit_prompt(draft, prompt) when is_binary(prompt) and byte_size(prompt) in 1..65_536 do
    {:ok, Map.put(draft, "prompt_template", prompt),
     if(prompt == draft["prompt_template"], do: [], else: ["prompt_template"])}
  end

  defp edit_prompt(_draft, _other),
    do:
      {:error,
       Error.new(:invalid_params, %{
         field: "prompt_template",
         reason: "the prompt is text of 1 to 65536 bytes"
       })}

  defp edit_budget(draft, nil), do: {:ok, draft, []}

  defp edit_budget(draft, micros)
       when is_integer(micros) and micros >= 1 and micros <= @max_budget_micros do
    same? = get_in(draft, ["terms", "budget_micros"]) == micros

    {:ok, put_in(draft, ["terms", "budget_micros"], micros),
     if(same?, do: [], else: ["budget_micros"])}
  end

  defp edit_budget(_draft, _other),
    do:
      {:error,
       Error.new(:invalid_params, %{
         field: "budget_micros",
         reason: "a run's budget is 1 to #{@max_budget_micros} micros"
       })}

  # -- made ---------------------------------------------------------------------------

  # What a yes carries beside the draft: the proposal answered, the head to keep, and who
  # runs it once, where they asked.
  defp yes(id, head, runner), do: %{id: id, head: head, runner: runner}

  defp made(worker, session, team, owner, draft, edited, %{id: id} = yes) do
    artifact = draft["artifact"] || %{}

    Repo.transaction(fn ->
      with {:ok, principal} <- own_principal(team, owner, session.profile, "proposal"),
           {:ok, trigger} <- put_trigger(team, owner, principal, draft, session),
           :ok <- grant(artifact["id"], owner, principal) do
        keep_yes(trigger.id, team, owner, session, id, artifact["id"], trigger.name, yes.head)

        trigger
      else
        {:error, %Error{} = error} -> Repo.rollback(error)
      end
    end)
    |> case do
      {:ok, trigger} ->
        result = %{
          "team" => team.name,
          "name" => trigger.name,
          "url" => triggers_url(team.name, trigger.name),
          "artifact_url" => artifact["url"],
          "cron" => trigger.source["cron"]
        }

        # The pod first, since starting a run waits for a pod.
        told = if yes.runner, do: Map.put(result, "run_now", true), else: result
        tell(worker, session, id, "accepted", told, edited, owner)
        {:ok, result |> Map.put("edited", edited) |> run_once(yes.runner, trigger)}

      {:error, %Error{} = error} ->
        {:error, error}
    end
  end

  defp handed_over(worker, session, team, id, draft, edited, user, head) do
    artifact = get_in(draft, ["artifact", "id"])

    # What waited for an earlier yes to the same report is this one's to replace.
    Repo.delete_all(
      from(m in Made,
        where: is_nil(m.trigger_id) and m.team_id == ^team.id and m.artifact_id == ^artifact
      )
    )

    trigger = %Trigger{
      team: team,
      name: free_name(team, draft["name"] || "rerun-report"),
      principal_id: nil,
      profile: draft["profile"] || session.profile,
      agent: draft["agent"],
      enabled: true,
      source: draft["source"],
      prompt_template: draft["prompt_template"],
      terms: draft["terms"],
      visibility: draft["visibility"],
      review: "required",
      notify: [user.subject],
      concurrency: 1
    }

    if head, do: keep_yes(nil, team, user, session, id, artifact, trigger.name, head)

    notes =
      [
        "Triggers on this plane are kept in a repository: commit this file there.",
        "spec.principal is a principal of #{team.name}'s that a team admin names; this file names none."
      ] ++
        if(head,
          do: ["Keep the name: the plane finds the files each run starts from by it."],
          else: []
        )

    yaml = Gitops.yaml(GitopsTriggers.manifest(trigger), notes)
    result = %{"yaml" => yaml, "path" => "triggers/#{team.name}/#{trigger.name}.yaml"}
    tell(worker, session, id, "accepted", result, edited, user)
    {:ok, Map.put(result, "edited", edited)}
  end

  defp keep_yes(trigger_id, team, owner, session, proposal, artifact_id, name, head) do
    Repo.insert_all(Made, [
      Map.merge(
        %{
          trigger_id: trigger_id,
          team_id: team.id,
          user_id: owner.id,
          session_id: session.id,
          proposal: proposal,
          artifact_id: artifact_id,
          name: name,
          inserted_at: DateTime.utc_now()
        },
        head || %{}
      )
    ])
  end

  # One ordinary run by the owner's hand, as Run now does. The trigger stays on if it cannot
  # start, and the answer says why.
  defp run_once(result, user, _trigger) when user in [nil, false], do: result

  defp run_once(result, %User{} = user, trigger) do
    case Own.run(user, trigger.id) do
      {:ok, %{"run" => run, "session_id" => session_id, "state" => state}} ->
        Map.put(result, "run", %{"id" => run["id"], "session_id" => session_id, "state" => state})

      {:error, %Error{} = error} ->
        Map.put(result, "run_error", reason_of(error))
    end
  end

  defp reason_of(%Error{data: %{reason: reason}}) when is_binary(reason), do: reason
  defp reason_of(%Error{message: message}), do: message

  @doc """
  The owner's own principal in the team, `svc:<team>/own-<handle>`, sponsored by them, made
  once and reused, with `profile` among its own; `via` is what the audit row of its making
  says asked for it (`proposal` or `own`). Its secret is never shown: nothing signs in as it
  but the plane's triggers.
  """
  @spec own_principal(Team.t(), User.t(), String.t(), String.t()) ::
          {:ok, ServicePrincipal.t()} | {:error, Error.t()}
  def own_principal(team, owner, profile, via) do
    subject = own_subject(team.name, owner.subject)

    case Principals.get(subject) do
      nil ->
        make_own(team, owner, profile, via)

      %ServicePrincipal{sponsor_subject: sponsor} = principal when sponsor == owner.subject ->
        reuse_own(principal, team, profile)

      _somebody_else ->
        {:error,
         Error.new(:conflict, %{
           reason: "the principal #{subject} is somebody else's; a team admin can rename it"
         })}
    end
  end

  defp make_own(team, owner, profile, via) do
    attrs = %{
      "name" => own_name(owner.subject),
      "description" =>
        "#{owner.display_name || owner.subject}'s own, for the triggers they turned on themselves",
      "profiles" => [profile],
      "sponsor" => owner.subject
    }

    case Principals.create(team, attrs, owner.subject) do
      {:ok, principal, _secret} ->
        {:ok, _} =
          Audit.record(owner.subject, "principal.create", principal.subject, %{
            "team" => team.name,
            "profiles" => principal.profiles,
            "sponsor" => principal.sponsor_subject,
            "via" => via
          })

        {:ok, principal}

      {:error, reason} ->
        {:error, own_refusal(team, "could not be made: #{inspect(reason)}")}
    end
  end

  defp reuse_own(principal, team, profile) do
    cond do
      not ServicePrincipal.enabled?(principal) ->
        {:error,
         Error.new(:forbidden, %{
           reason:
             "your own principal in #{team.name}, #{principal.subject}, is turned off; a team admin can turn it on again"
         })}

      profile in principal.profiles ->
        {:ok, principal}

      true ->
        with {:error, reason} <- Principals.add_profile(principal, profile),
             do: {:error, own_refusal(team, "cannot use #{profile}: #{inspect(reason)}")}
    end
  end

  defp own_refusal(team, why),
    do: Error.new(:conflict, %{reason: "your own principal in #{team.name} #{why}"})

  @doc """
  The subject of a person's own principal in a team, `svc:<team>/own-<handle>`, as a yes
  makes it; whether it is theirs is its sponsor's question, not its name's.
  """
  @spec own_subject(String.t(), String.t()) :: String.t()
  def own_subject(team_name, person_subject),
    do: ServicePrincipal.subject(team_name, own_name(person_subject))

  defp own_name(subject) do
    handle =
      subject
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 58)
      |> String.trim("-")

    "own-" <> if(handle == "", do: "person", else: handle)
  end

  defp put_trigger(team, owner, principal, draft, session) do
    name = free_name(team, draft["name"] || "rerun-report")

    attrs = %{
      "name" => name,
      "principal" => principal.subject,
      "profile" => session.profile,
      "agent" => draft["agent"],
      "enabled" => true,
      "source" => draft["source"],
      "prompt_template" => draft["prompt_template"],
      "terms" => Map.put_new(draft["terms"] || %{}, "budget_micros", @default_budget_micros),
      "visibility" => if(session.visibility == "team", do: "team", else: "private"),
      "review" => "required",
      "notify" => [owner.subject],
      "concurrency" => 1
    }

    with {:ok, trigger} <- Triggers.put(team, attrs, owner.subject) do
      {:ok, revision} = Triggers.revise(trigger)

      {:ok, _} =
        Audit.record(owner.subject, "trigger.put", "#{team.name}/#{name}", %{
          "via" => "proposal",
          "session" => session.id,
          "principal" => principal.subject,
          "__revision__" => revision.revision,
          "__revision_hash__" => revision.hash
        })

      {:ok, trigger}
    end
  end

  # A name no trigger of the team has, and none waiting for a commit.
  defp free_name(team, name) do
    Enum.find(
      Stream.concat([name], Stream.map(2..99, &"#{String.slice(name, 0, 59)}-#{&1}")),
      fn candidate ->
        is_nil(Triggers.get(team, candidate)) and not waiting?(team, candidate)
      end
    ) || name
  end

  defp waiting?(team, name) do
    Repo.exists?(
      from(m in Made, where: is_nil(m.trigger_id) and m.team_id == ^team.id and m.name == ^name)
    )
  end

  # A run publishes the next version as the principal: a team's artifact is the team's,
  # which the principal is in; one the owner holds alone needs a grant by name.
  defp grant(nil, _owner, _principal), do: :ok

  defp grant(artifact_id, owner, principal) do
    case Repo.get(Artifact, artifact_id) do
      %{owner_team_id: nil} = artifact ->
        case People.grant(artifact, owner, principal.subject, "edit") do
          {:ok, _} -> :ok
          {:error, %Error{} = error} -> {:error, error}
        end

      %{} ->
        :ok

      nil ->
        {:error,
         Error.new(:not_found, %{
           id: artifact_id,
           reason: "the artifact the proposal reruns is gone"
         })}
    end
  end

  defp tell(worker, session, id, decision, result, edited, owner) do
    Router.notify(worker, "session.proposal.decided", %{
      "session_id" => session.id,
      "epoch" => session.epoch,
      "id" => id,
      "decision" => decision,
      "result" => result,
      "edited" => edited,
      "by" => owner.subject,
      "by_name" => owner.display_name
    })
  end

  defp triggers_url(team, name) do
    case Artifacts.console_url() do
      nil -> nil
      console -> console <> "#/triggers/" <> URI.encode(team) <> "/" <> URI.encode(name)
    end
  end
end
